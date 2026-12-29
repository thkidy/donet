import Foundation
import Testing
@testable import AuraAgent

@Suite struct AgentQueueTests {
    @Test @MainActor func requiresExplicitAccessAndConsent() throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let queue = AgentQueue(directory: fixture.directory, infer: { _ in "Ответ" })
        #expect(throws: AgentError.self) { try queue.add(kind: .ask, prompt: "План") }
        queue.setAccess(level: 2, folder: fixture.project, localOnly: false)
        #expect(throws: AgentError.self) { try queue.add(kind: .project, folder: fixture.project) }
        #expect(throws: AgentError.self) { try queue.add(kind: .ask, prompt: "Test", trigger: .onChange) }
        queue.setAccess(level: 3, folder: fixture.project, localOnly: false)
        #expect(throws: AgentError.self) { try queue.add(kind: .project, folder: fixture.directory) }
        #expect(throws: AgentError.self) { try queue.add(kind: .build, folder: fixture.project) }
        #expect(throws: AgentError.self) {
            try queue.add(kind: .test, folder: fixture.project, trigger: .hourly, allowExecution: true)
        }
        queue.setAccess(level: 4, folder: fixture.project, localOnly: true)
        #expect(throws: AgentError.self) { try queue.add(kind: .test, folder: fixture.project, allowExecution: true) }
        #expect(queue.jobs.isEmpty)
        queue.setAccess(level: 4, folder: fixture.project, localOnly: false)
        let id = try queue.add(kind: .test, folder: fixture.project, trigger: .daily, start: .distantFuture, allowExecution: true)
        #expect(queue.jobs.first?.state == .queued)
        queue.setAccess(level: 4, folder: fixture.project, localOnly: true)
        #expect(queue.jobs.first?.state == .paused)
        queue.setAccess(level: 4, folder: fixture.project, localOnly: false)
        queue.resume(id)
        #expect(queue.errorMessage != nil)
        #expect(queue.jobs.first?.state == .paused)
        queue.resume(id, allowExecution: true)
        #expect(queue.jobs.first?.state == .queued)
    }

    @Test @MainActor func serialAndBounded() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let probe = AgentProbe()
        var notices: [String] = []
        let queue = AgentQueue(directory: fixture.directory, infer: probe.infer, notify: { notices.append($0) })
        queue.setAccess(level: 2, folder: nil, localOnly: true)
        try queue.add(kind: .ask, prompt: "Первая цель")
        try queue.add(kind: .ask, prompt: "Вторая цель")
        #expect(queue.runningCount == 1)
        try await eventually { queue.jobs.allSatisfy { $0.state == .completed } }
        #expect(await probe.maximum == 1)
        #expect(await probe.calls == 6)
        #expect(queue.jobs.last?.report == "Ответ номер 6")
        #expect(notices.count == 2)
        #expect(!notices.joined().contains("цель"))
        let archive = AgentStorage(directory: fixture.directory)
        let attrs = try FileManager.default.attributesOfItem(atPath: archive.location.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        #expect(try archive.load().last?.report == "Ответ номер 6")
    }

    @Test @MainActor func pauseCancelRemoveAndWake() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let queue = fixture.queue()
        let id = try queue.add(kind: .ask, prompt: "План", trigger: .onWake)
        #expect(queue.jobs.first?.nextRun == nil)
        queue.willSleep()
        queue.receive(.onWake)
        #expect(queue.jobs.first?.runs == 0)
        queue.didWake()
        #expect(queue.jobs.first?.state == .running)
        queue.pause(id)
        #expect(queue.jobs.first?.state == .paused)
        queue.runNow(id)
        try await eventually { queue.jobs.first?.state == .queued && queue.jobs.first?.report == "Ответ" }
        #expect(queue.jobs.first?.runs == 2)
        queue.setAccess(level: 1, folder: nil, localOnly: true)
        #expect(queue.jobs.first?.state == .paused)
        queue.cancel(id)
        #expect(queue.jobs.first?.state == .cancelled)
        queue.remove(id)
        #expect(try AgentStorage(directory: fixture.directory).load().isEmpty)
    }

    @Test @MainActor func recoverWithoutReplayingCode() throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        do {
            let queue = fixture.queue(level: 4, local: false)
            try queue.add(kind: .build, folder: fixture.project, trigger: .hourly, start: .distantFuture, allowExecution: true)
            try queue.add(kind: .ask, prompt: "План", start: .distantFuture)
        }
        let loaded = fixture.queue(level: 4, local: false)
        #expect(loaded.jobs.first?.state == .paused)
        #expect(loaded.jobs.last?.state == .queued)
        let id = try #require(loaded.jobs.first?.id)
        loaded.runNow(id)
        #expect(loaded.jobs.first?.state == .paused)
    }

    @Test @MainActor func protectStorageAndSecrets() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let queue = fixture.queue { _ in "Bearer abc" }
        for forbidden in ["API_key=123", "Мой пароль abc", "sk-abcdefghijklmn", "Bearer abc"] {
            #expect(throws: AgentError.self) { try queue.add(kind: .ask, prompt: forbidden) }
        }
        try queue.add(kind: .ask, prompt: "Текст")
        try await eventually { queue.jobs.first?.state == .failed }
        let archive = AgentStorage(directory: fixture.directory)
        #expect(try !String(contentsOf: archive.location, encoding: .utf8).contains("Bearer"))
        try Data("corrupt".utf8).write(to: archive.location)
        let restored = fixture.queue()
        #expect(restored.errorMessage != nil)
        #expect(throws: AgentError.self) { try restored.add(kind: .ask, prompt: "Задача") }
        #expect(try String(contentsOf: archive.location, encoding: .utf8) == "corrupt")
    }

    @Test @MainActor func repeatedFailuresAndTimeout() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let queue = fixture.queue { _ in throw AgentError.model }
        let id = try queue.add(kind: .ask, prompt: "Что нового?", trigger: .hourly)
        try await eventually { queue.jobs.first?.state == .queued }
        queue.runNow(id)
        try await eventually { queue.jobs.first?.state == .queued }
        let job = try #require(queue.jobs.first)
        #expect(job.report.contains("Повторяется"))
        await #expect(throws: AgentError.timeout) {
            try await AgentWorker.run(job, infer: { _ in
                try await Task.sleep(for: .seconds(5))
                return "Пропущено"
            }, timeout: .milliseconds(40))
        }
    }

    @Test @MainActor func earlyManualRunPreservesFirstScheduledDate() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let queue = fixture.queue()
        let future = Date.now.addingTimeInterval(3 * 86_400)
        for trigger in [AgentTrigger.every15Minutes, .hourly, .daily] {
            let id = try queue.add(kind: .ask, prompt: "План", trigger: trigger, start: future)
            queue.runNow(id)
            try await eventually {
                queue.jobs.first(where: { $0.id == id })?.state == .queued
            }
            let job = try #require(queue.jobs.first(where: { $0.id == id }))
            #expect(job.runs == 1)
            #expect(job.nextRun == future)
        }
        #expect(queue.runningCount == 0)
    }

    @Test @MainActor func dailyQuotaSurvivesRestartAndManualRetry() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let since = Date.now.addingTimeInterval(-600)
        let id = UUID()
        var job = AgentJob(id: id, kind: .ask, trigger: .hourly, prompt: "План",
                           folder: nil, start: since, nextRun: .now)
        job.windowStart = since
        job.windowRuns = 96
        job.runs = 96
        try AgentStorage(directory: fixture.directory).save([job])
        let probe = AgentProbe()
        let queue = fixture.queue(infer: probe.infer)
        let next = since.addingTimeInterval(86_400)
        #expect(queue.jobs.first?.nextRun == next)
        #expect(queue.runningCount == 0)

        // Neither retry nor pause/resume must bypass the persisted quota.
        queue.runNow(id)
        #expect(queue.jobs.first?.nextRun == next)
        queue.pause(id)
        queue.resume(id)
        #expect(queue.jobs.first?.nextRun == next)
        #expect(queue.jobs.first?.runs == 96)
        #expect(await probe.calls == 0)
        let persisted = try #require(AgentStorage(directory: fixture.directory).load().first)
        #expect(persisted.windowRuns == 96)
        #expect(persisted.nextRun == next)
    }

    @Test @MainActor func elapsedQuotaWindowResetsOnNextRun() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let past = Date.now.addingTimeInterval(-90_000)
        var job = AgentJob(id: UUID(), kind: .ask, trigger: .hourly, prompt: "План",
                           folder: nil, start: past, nextRun: .now)
        job.windowStart = past
        job.windowRuns = 96
        job.runs = 96
        try AgentStorage(directory: fixture.directory).save([job])
        let queue = fixture.queue()
        try await eventually { queue.jobs.first?.state == .queued }
        let completed = try #require(queue.jobs.first)
        #expect(completed.runs == 97)
        #expect(completed.windowRuns == 1)
        #expect((completed.windowStart ?? .distantPast) > past)
        #expect(completed.report == "Ответ")
    }

    @Test @MainActor func thirdAutomaticFailurePausesAndPersists() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let id = UUID()
        var job = AgentJob(id: id, kind: .ask, trigger: .hourly, prompt: "План",
                           folder: nil, start: .now, nextRun: .now)
        job.runs = 2
        job.consecutiveFailures = 2
        job.lastFailure = AgentError.model.localizedDescription
        try AgentStorage(directory: fixture.directory).save([job])
        let queue = fixture.queue { _ in throw AgentError.model }
        try await eventually { queue.jobs.first?.state == .paused }
        #expect(queue.jobs.first?.runs == 3)
        #expect(queue.jobs.first?.consecutiveFailures == 3)
        #expect(queue.jobs.first?.steps.last?.contains("Три ошибки подряд") == true)
        let persisted = try #require(AgentStorage(directory: fixture.directory).load().first)
        #expect(persisted.state == .paused)
        #expect(persisted.consecutiveFailures == 3)
    }

    @Test @MainActor func interruptedRunningJobDoesNotReplayOnAccess() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let id = UUID()
        var job = AgentJob(id: id, kind: .ask, trigger: .once, prompt: "План",
                           folder: nil, start: .now, nextRun: nil)
        job.state = .running
        job.runs = 1
        job.lastStarted = .now
        try AgentStorage(directory: fixture.directory).save([job])
        let probe = AgentProbe()
        let queue = fixture.queue(infer: probe.infer)
        #expect(queue.jobs.first?.state == .paused)
        #expect(queue.runningCount == 0)
        #expect(await probe.calls == 0)
        #expect(try AgentStorage(directory: fixture.directory).load().first?.state == .paused)

        queue.resume(id)
        try await eventually { queue.jobs.first?.state == .completed }
        #expect(queue.jobs.first?.runs == 2)
        #expect(await probe.calls == 3)
    }

    @Test @MainActor func sleepStopsTextWorkAndResumeKeepsOneLane() async throws {
        let fixture = try AgentFixture()
        defer { fixture.remove() }
        let probe = AgentProbe(holdFirstUntilCancelled: true)
        let queue = fixture.queue(infer: probe.infer)
        _ = try queue.add(kind: .ask, prompt: "План")
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await probe.calls == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await probe.calls == 1)
        queue.willSleep()
        #expect(queue.jobs.first?.state == .queued)
        #expect(queue.jobs.first?.runs == 1)
        // Require the old worker to acknowledge cancellation and leave its
        // lane before wake; sleep must not enqueue another inference step.
        let cancelled = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await probe.cancelledFirstCall) && ContinuousClock.now < cancelled {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await probe.cancelledFirstCall)
        // Wait for the queue itself to complete cleanup; cancellation of the
        // mock alone would be too early to prove schedule() stayed asleep.
        try await eventually { !queue.laneOccupied }
        #expect(queue.jobs.first?.state == .queued)
        #expect(await probe.calls == 1)
        queue.didWake()
        try await eventually { queue.jobs.first?.state == .completed }
        #expect(queue.jobs.first?.runs == 2)
        #expect(await probe.maximum == 1)
        #expect(await probe.calls == 4)
    }

    @Test func skipMissedPeriods() throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let late = start.addingTimeInterval(3_601)
        #expect(AgentTrigger.once.following(start: start, after: late) == nil)
        #expect(AgentTrigger.every15Minutes.following(start: start, after: late) == start.addingTimeInterval(4_500))
        #expect(AgentTrigger.hourly.following(start: start, after: late) == start.addingTimeInterval(7_200))
        let daily = try #require(AgentTrigger.daily.following(start: start, after: late))
        #expect(Calendar.current.component(.hour, from: daily) == Calendar.current.component(.hour, from: start))
    }
}
