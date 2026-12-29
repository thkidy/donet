import Foundation
import Observation

@MainActor @Observable
public final class AgentQueue {
    public private(set) var jobs: [AgentJob] = []
    public var errorMessage: String?
    public var runningCount: Int { jobs.filter { $0.state == .running }.count }

    public private(set) var draftingWorkflow = false
    /// Retained through cancellation until the actual worker has returned.
    public private(set) var laneOccupied = false
    @ObservationIgnored private var accessRevision = UUID()
    private let storage: AgentStorage
    private let infer: @Sendable (String) async throws -> String
    private let planInfer: @Sendable (String) async throws -> String
    private let notify: @MainActor (String) -> Void
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var storageBlocked = false
    @ObservationIgnored private var level = 1
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var localOnly = true
    @ObservationIgnored private var grants: Set<UUID> = []
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var activeID: UUID?
    @ObservationIgnored private var system: SystemEvents?
    @ObservationIgnored private var monitor: ProjectEvents?
    @ObservationIgnored private var sleeping = false

    public init(directory: URL,
                infer: @escaping @Sendable (String) async throws -> String,
                planInfer: (@Sendable (String) async throws -> String)? = nil,
                notify: @escaping @MainActor (String) -> Void = { _ in }) {
        storage = AgentStorage(directory: directory)
        self.infer = infer
        self.planInfer = planInfer ?? infer
        self.notify = notify
        do {
            jobs = try storage.load()
            for index in jobs.indices {
                let job = jobs[index]
                if job.state == .running || (job.requiresReview && job.state == .queued) {
                    jobs[index].state = .paused
                    jobs[index].record("После перезапуска требуется возобновление")
                }
            }
        } catch { blockStorage() }
    }

    isolated deinit {
        timer?.cancel()
        worker?.cancel()
    }

    /// Access must be supplied by the host before any task, observation or
    /// scheduled work can start. Code-execution grants are memory-only.
    public func setAccess(level: Int, folder: URL?, localOnly: Bool) {
        let allowed = (1...4).contains(level) ? level : 1
        let root = folder?.isFileURL == true ? folder?.standardizedFileURL.resolvingSymlinksInPath() : nil
        guard !configured || self.level != allowed || self.folder != root || self.localOnly != localOnly else { return }
        accessRevision = UUID()
        configured = true
        self.level = allowed
        self.folder = root
        self.localOnly = localOnly
        monitor = nil
        guard !storageBlocked else { return }
        for index in jobs.indices where jobs[index].state == .running || jobs[index].state == .queued {
            if !permitted(jobs[index]) { suspend(index, reason: "Доступ отозван") }
        }
        if jobs.isEmpty || persist() { schedule() }
    }

    @discardableResult
    public func add(kind: AgentKind, prompt: String = "", folder: URL? = nil,
                    trigger: AgentTrigger = .once, start: Date = .now,
                    allowExecution: Bool = false) throws -> UUID {
        guard !storageBlocked else { throw AgentError.storage }
        guard jobs.count < 64 else { throw AgentError.limit }
        guard kind != .workflow else { throw AgentError.review }
        let text = kind == .ask ? prompt.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let root: URL?
        if kind == .ask {
            guard trigger != .onChange else { throw AgentError.event }
            guard text.count <= 2400, text.utf8.count <= 9600, AgentWorker.accepts(text) else { throw AgentError.prompt }
            root = nil
        } else {
            guard level >= 3, let folder, folder.isFileURL else { throw AgentError.folder }
            root = folder.standardizedFileURL.resolvingSymlinksInPath()
            guard root == self.folder else { throw AgentError.access }
        }
        var job = AgentJob(id: UUID(), kind: kind, trigger: trigger, prompt: text,
                           folder: root, start: start, nextRun: trigger.isEvent ? nil : start,
                           identity: try root.map(FolderIdentity.init))
        try authorize(job, allowExecution: allowExecution)
        job.record("Добавлено · \(trigger.title)")
        jobs.append(job)
        guard persist() else { throw AgentError.storage }
        schedule()
        return job.id
    }

    private func workflowScope(goal: String, root: URL, allowCode: Bool) throws -> FolderIdentity {
        guard configured, !storageBlocked, !sleeping, level >= 3, root == folder, !allowCode || !localOnly
        else { throw AgentError.access }
        guard ProjectWorkflow.validGoal(goal) else { throw AgentError.prompt }
        return try FolderIdentity(root)
    }

    /// Prepare an inert draft for the *exact* selected tools, goal and folder.
    public func manualWorkflow(goal: String, folder: URL, actions: [WorkflowAction], allowCode: Bool) throws -> WorkflowDraft {
        let text = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = try workflowScope(goal: text, root: folder, allowCode: allowCode)
        guard ProjectWorkflow.valid(actions, allowCode: allowCode) else { throw AgentError.plan }
        return WorkflowDraft(goal: text, folder: folder, actions: actions, identity: identity, revision: accessRevision)
    }

    /// Ask only the local model. Never reads project data or executes proposed steps.
    public func proposeWorkflow(goal: String, folder: URL, allowCode: Bool) async throws -> WorkflowDraft {
        let text = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = try workflowScope(goal: text, root: folder, allowCode: allowCode)
        let revision = accessRevision
        guard worker == nil, !draftingWorkflow else { throw AgentError.busy }
        draftingWorkflow = true
        defer { draftingWorkflow = false; schedule() }
        try Task.checkCancellation()
        let output = try await planInfer(ProjectWorkflow.planningPrompt(goal: text, allowCode: allowCode))
        try Task.checkCancellation()
        guard revision == accessRevision,
              try workflowScope(goal: text, root: folder, allowCode: allowCode) == identity else { throw AgentError.access }
        let parsed = try ProjectWorkflow.parse(output, allowCode: allowCode)
        return WorkflowDraft(goal: text, folder: folder, actions: parsed, identity: identity, revision: revision)
    }

    @discardableResult
    public func addWorkflow(_ draft: WorkflowDraft, confirmed: Bool) throws -> UUID {
        guard confirmed else { throw AgentError.review }
        guard jobs.count < 64 else { throw AgentError.limit }
        let code = draft.actions.contains(where: \.executesCode)
        guard accessRevision == draft.revision, try workflowScope(goal: draft.goal, root: draft.folder, allowCode: code) == draft.identity
        else { throw AgentError.access }
        var job = AgentJob(id: UUID(), kind: .workflow, trigger: .once, prompt: draft.goal, folder: draft.folder,
                           start: .now, nextRun: .now, workflow: draft.actions, identity: draft.identity)
        try authorize(job, allowExecution: confirmed)
        job.record("Подтверждён точный план · шагов \(draft.actions.count)")
        jobs.append(job)
        guard persist() else { throw AgentError.storage }
        schedule()
        return job.id
    }

    public func pause(_ id: UUID) {
        guard let index = index(id), jobs[index].state == .running || jobs[index].state == .queued else { return }
        suspend(index, reason: "Приостановлено")
        if persist() { schedule() }
    }

    public func cancel(_ id: UUID) {
        guard let index = index(id), [.queued, .running, .paused].contains(jobs[index].state) else { return }
        suspend(index, reason: "Отменено")
        jobs[index].state = .cancelled
        jobs[index].nextRun = nil
        if persist() { schedule() }
    }

    public func remove(_ id: UUID) {
        guard let index = index(id) else { return }
        if activeID == id { worker?.cancel() }
        grants.remove(id)
        jobs.remove(at: index)
        if persist() { schedule() }
    }

    public func resume(_ id: UUID, allowExecution: Bool = false) {
        guard let index = index(id), [.paused, .failed].contains(jobs[index].state) else { return }
        enqueue(index, now: false, allowExecution: allowExecution)
    }

    public func runNow(_ id: UUID, allowExecution: Bool = false) {
        guard let index = index(id), jobs[index].state != .running else { return }
        enqueue(index, now: true, allowExecution: allowExecution)
    }

    private func enqueue(_ index: Int, now: Bool, allowExecution: Bool) {
        do { try authorize(jobs[index], allowExecution: allowExecution) }
        catch { errorMessage = error.localizedDescription; return }
        jobs[index].state = .queued
        jobs[index].consecutiveFailures = 0
        if now { jobs[index].nextRun = .now }
        else if !jobs[index].trigger.isEvent && jobs[index].nextRun == nil {
            jobs[index].nextRun = max(.now, jobs[index].start)
        }
        jobs[index].record(now ? "Ручной запуск" : "Возобновлено")
        if persist() { schedule() }
    }

    private func inScope(_ job: AgentJob) -> Bool {
        guard configured, !storageBlocked, level >= 2 else { return false }
        if job.kind == .ask {
            return job.folder == nil && job.trigger != .onChange && AgentWorker.accepts(job.prompt)
        }
        guard level >= 3, let root = job.folder, root == folder,
              let identity = try? FolderIdentity(root), identity == job.identity else { return false }
        if job.kind == .workflow {
            guard job.trigger == .once, let actions = job.workflow, ProjectWorkflow.validGoal(job.prompt),
                  ProjectWorkflow.valid(actions, allowCode: !localOnly) else { return false }
        }
        return !job.requiresExecution || (!localOnly && (job.trigger == .once || level == 4))
    }

    private func permitted(_ job: AgentJob) -> Bool {
        inScope(job) && (!job.requiresReview || grants.contains(job.id))
    }

    private func authorize(_ job: AgentJob, allowExecution: Bool) throws {
        guard inScope(job) else { throw AgentError.access }
        if job.requiresReview {
            guard allowExecution else { throw job.kind == .workflow ? AgentError.review : AgentError.consent }
            grants.insert(job.id)
        }
    }

    private func index(_ id: UUID) -> Int? {
        guard !storageBlocked else { return nil }
        return jobs.firstIndex { $0.id == id }
    }

    private func suspend(_ index: Int, reason: String) {
        let id = jobs[index].id
        if activeID == id { worker?.cancel() }
        grants.remove(id)
        jobs[index].state = .paused
        jobs[index].record(reason)
    }

    private func persist() -> Bool {
        guard !storageBlocked else { return false }
        do { try storage.save(jobs); return true }
        catch { blockStorage(); return false }
    }

    private func blockStorage() {
        storageBlocked = true
        timer?.cancel()
        worker?.cancel()
        system = nil
        monitor = nil
        grants.removeAll()
        for index in jobs.indices where jobs[index].state == .running || jobs[index].state == .queued {
            jobs[index].state = .paused
        }
        errorMessage = AgentError.storage.localizedDescription
    }

    /// At most one command or inference at a time. Cancellation keeps the lane
    /// occupied until the old process has exited, even after remove + re-add.
    private func schedule() {
        timer?.cancel()
        timer = nil
        guard configured, !storageBlocked else { return }
        updateObservers()
        guard !sleeping, worker == nil, !draftingWorkflow, !storageBlocked else { return }
        let due = jobs.filter { $0.state == .queued && $0.nextRun != nil }
            .min { ($0.nextRun ?? .distantFuture) < ($1.nextRun ?? .distantFuture) }
        guard let job = due, let at = job.nextRun else { return }
        let remaining = at.timeIntervalSinceNow
        if remaining > 0 {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(min(remaining, 86_400))) }
                catch { return }
                self?.schedule()
            }
            return
        }
        guard let index = index(job.id) else { return }
        guard permitted(job) else {
            suspend(index, reason: "Требуется доступ к задаче")
            if persist() { schedule() }
            return
        }
        start(index)
    }

    private func start(_ index: Int) {
        let now = Date.now
        if let since = jobs[index].windowStart, now.timeIntervalSince(since) < 86_400 {
            let maxRuns = jobs[index].requiresExecution ? 24 : 96
            if jobs[index].windowRuns >= maxRuns {
                jobs[index].nextRun = since.addingTimeInterval(86_400)
                jobs[index].record("Достигнут суточный лимит запусков")
                if persist() { schedule() }
                return
            }
        } else {
            jobs[index].windowStart = now
            jobs[index].windowRuns = 0
        }
        jobs[index].state = .running
        jobs[index].runs += 1
        jobs[index].windowRuns += 1
        jobs[index].lastStarted = now
        jobs[index].nextRun = nil
        jobs[index].record("Запуск №\(jobs[index].runs)")
        guard persist() else { return }
        let job = jobs[index]
        activeID = job.id
        laneOccupied = true
        worker = Task { [weak self, infer] in
            let result: AgentResult
            do {
                // Bind each visible checkpoint to this job and this live grant.
                // The actor cannot dispatch a later step after pause/revoke/change-folder.
                let owner = self
                result = try await AgentWorker.run(job, infer: infer) { label in
                    guard let owner else { throw CancellationError() }
                    try await owner.workflowCheckpoint(job.id, label: label)
                }
            }
            catch {
                let reason = (error as? AgentError ?? .run).localizedDescription
                result = AgentResult(report: reason, steps: [], failure: reason)
            }
            self?.finish(job.id, result: Task.isCancelled ? nil : result)
        }
    }

    private func workflowCheckpoint(_ id: UUID, label: String) throws {
        try Task.checkCancellation()
        guard activeID == id, let i = index(id), jobs[i].state == .running,
              jobs[i].kind == .workflow, permitted(jobs[i]) else { throw AgentError.access }
        jobs[i].record(label)
        guard persist() else { throw AgentError.storage }
    }

    private func finish(_ id: UUID, result: AgentResult?) {
        worker = nil
        activeID = nil
        laneOccupied = false
        defer { schedule() }
        guard let result, let index = index(id), jobs[index].state == .running else { return }
        var job = jobs[index]
        for step in result.steps { job.record(step) }
        job.report = result.report
        if let failure = result.failure {
            job.consecutiveFailures += 1
            job.record("Ошибка · \(failure)")
            if job.lastFailure == failure { job.report += "\nПовторяется ошибка той же категории." }
        } else {
            job.consecutiveFailures = 0
            job.record("Завершено")
        }
        job.lastFailure = result.failure
        if job.trigger == .once {
            job.state = result.failure == nil ? .completed : .failed
            grants.remove(id)
        } else {
            job.state = .queued
            if !job.trigger.isEvent { job.nextRun = job.trigger.following(start: job.start, after: .now) }
            if job.consecutiveFailures >= 3 {
                job.record("Три ошибки подряд. Автоматический запуск приостановлен")
                job.state = .paused
                grants.remove(id)
            }
        }
        jobs[index] = job
        guard persist() else { return }
        notify(result.failure == nil ? "Задача Donet завершена" : "Задача Donet завершилась с ошибкой")
    }

    private func updateObservers() {
        let pending = jobs.filter { $0.state == .queued || $0.state == .running }
        if pending.isEmpty {
            system = nil
            monitor = nil
            sleeping = false
            return
        }
        if system == nil {
            system = SystemEvents(
                sleep: { [weak self] in self?.willSleep() },
                wake: { [weak self] in self?.didWake() },
                clockChange: { [weak self] in self?.schedule() }
            )
        }
        guard !sleeping, pending.contains(where: { $0.trigger == .onChange }) else {
            monitor = nil
            return
        }
        if monitor == nil, let root = folder {
            do {
                monitor = try ProjectEvents(root: root) { [weak self] in
                    guard self?.folder == root else { return }
                    self?.receive(.onChange)
                }
            } catch {
                errorMessage = AgentError.watch.localizedDescription
                for index in jobs.indices where jobs[index].trigger == .onChange && jobs[index].state == .queued {
                    suspend(index, reason: AgentError.watch.localizedDescription)
                }
                _ = persist()
            }
        }
    }

    func receive(_ event: AgentTrigger) {
        guard configured, !sleeping, !storageBlocked, event.isEvent else { return }
        let now = Date.now
        var changed = false
        for index in jobs.indices {
            let job = jobs[index]
            guard job.trigger == event, job.start <= now, job.nextRun == nil,
                  job.state == .queued || job.state == .running else { continue }
            let earliest = (job.lastStarted ?? .distantPast).addingTimeInterval(30)
            jobs[index].nextRun = max(now.addingTimeInterval(event == .onChange ? 2 : 0), earliest)
            changed = true
        }
        if changed && persist() { schedule() }
    }

    func willSleep() {
        sleeping = true
        timer?.cancel()
        monitor = nil
        guard let id = activeID, let index = index(id), jobs[index].state == .running else { return }
        suspend(index, reason: "Прервано при переходе Mac в режим сна")
        if !jobs[index].requiresReview {
            jobs[index].state = .queued
            jobs[index].nextRun = .now
        }
        _ = persist()
    }

    func didWake() {
        sleeping = false
        receive(.onWake)
        schedule()
    }
}
