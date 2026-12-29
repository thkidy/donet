import Foundation

public enum AgentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case ask, project, build, test, workflow
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .ask: "Локальное поручение"
        case .project: "Сводка проекта"
        case .build: "Сборка SwiftPM"
        case .test: "Тесты SwiftPM"
        case .workflow: "План проверки проекта"
        }
    }
    public var requiresExecution: Bool { self == .build || self == .test }
}

public enum AgentTrigger: String, Codable, CaseIterable, Identifiable, Sendable {
    case once, every15Minutes, hourly, daily, onChange, onWake
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .once: "Один раз"
        case .every15Minutes: "Каждые 15 минут"
        case .hourly: "Каждый час"
        case .daily: "Ежедневно"
        case .onChange: "При изменении файлов"
        case .onWake: "При пробуждении Mac"
        }
    }
    var isEvent: Bool { self == .onWake || self == .onChange }

    /// Skip missed periods in a single operation, preserving the chosen phase.
    /// A manual run before the configured start is extra, not the first scheduled run.
    func following(start: Date, after: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .once, .onChange, .onWake: return nil
        case .daily:
            guard after >= start else { return start }
            let time = calendar.dateComponents([.hour, .minute, .second], from: start)
            return calendar.nextDate(after: after, matching: time, matchingPolicy: .nextTime)
        case .hourly, .every15Minutes:
            guard after >= start else { return start }
            let period = self == .hourly ? 3600.0 : 900.0
            let elapsed = after.timeIntervalSince(start)
            return start.addingTimeInterval((floor(elapsed / period) + 1) * period)
        }
    }
}

public enum AgentState: String, Codable, Sendable {
    case queued, running, paused, completed, failed, cancelled
    public var title: String {
        switch self {
        case .queued: "Ожидает"
        case .running: "В работе"
        case .paused: "На паузе"
        case .completed: "Выполнено"
        case .failed: "Ошибка"
        case .cancelled: "Отменено"
        }
    }
}

public struct AgentJob: Codable, Identifiable, Sendable {
    public let id: UUID
    public let kind: AgentKind
    public let trigger: AgentTrigger
    public let prompt: String
    public let folder: URL?
    public let start: Date
    public internal(set) var state: AgentState = .queued
    public internal(set) var nextRun: Date?
    public internal(set) var report = ""
    public internal(set) var steps: [String] = []
    public internal(set) var runs = 0
    public var title: String {
        if kind == .ask || kind == .workflow { return String(prompt.prefix(70)) }
        return kind.title + " · " + (folder?.lastPathComponent ?? "")
    }

    /// Optional for backward compatibility with v1 queue archives.
    public internal(set) var workflow: [WorkflowAction]? = nil
    public var requiresExecution: Bool {
        kind.requiresExecution || (kind == .workflow && workflow?.contains(where: \.executesCode) == true)
    }
    public var requiresReview: Bool { kind == .workflow || requiresExecution }

    var identity: FolderIdentity?
    var lastFailure: String?
    var consecutiveFailures = 0
    var lastStarted: Date?
    var windowStart: Date?
    var windowRuns = 0

    mutating func record(_ step: String) {
        let stamp = Date.now.formatted(date: .numeric, time: .standard)
        steps = Array((steps + ["\(stamp)  \(step)"]).suffix(30))
    }
}

struct FolderIdentity: Codable, Sendable, Equatable {
    let volume: UInt64
    let file: UInt64

    init(_ folder: URL) throws {
        guard folder.isFileURL, folder.path != "/",
              folder.path == folder.standardizedFileURL.resolvingSymlinksInPath().path,
              let attributes = try? FileManager.default.attributesOfItem(atPath: folder.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let volume = attributes[.systemNumber] as? NSNumber,
              let file = attributes[.systemFileNumber] as? NSNumber,
              (try? folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        else { throw AgentError.folder }
        self.volume = volume.uint64Value
        self.file = file.uint64Value
    }
}

enum AgentError: LocalizedError, Sendable {
    case storage, limit, access, folder, consent, prompt, event, timeout, watch, run, model, package, plan, busy, review
    var errorDescription: String? {
        switch self {
        case .plan: "Некорректный план: выберите допустимые шаги вручную или уточните цель."
        case .review: "Сначала просмотрите и подтвердите точные шаги для выбранной папки."
        case .busy: "Сначала дождитесь завершения текущей задачи или отмените её."
        case .storage: "Не удалось прочитать или сохранить очередь. Запуски приостановлены."
        case .limit: "Очередь заполнена. Удалите ненужные задачи."
        case .access: "Задача выходит за пределы разрешений. Проверьте режим, папку и уровень автономности."
        case .folder: "Выберите доступную локальную папку проекта в настройках."
        case .consent: "Подтвердите запуск кода доверенного проекта."
        case .prompt: "Нужна цель до 2400 знаков без паролей и ключей."
        case .event: "Наблюдение за файлами доступно только для проекта."
        case .timeout: "Истекло время выполнения задачи."
        case .watch: "Не удалось включить наблюдение за проектом."
        case .run: "Не удалось выполнить системную команду. Проверьте Command Line Tools."
        case .model: "Локальная модель не вернула безопасный ответ. Проверьте настройки модели."
        case .package: "В корне выбранной папки нужен обычный файл Package.swift."
        }
    }
}

struct AgentStorage {
    struct Archive: Codable {
        let version: Int
        let jobs: [AgentJob]
    }
    let location: URL
    init(directory: URL) {
        location = directory.appendingPathComponent("agent-v1.json")
    }

    func load() throws -> [AgentJob] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: location.path) else { return [] }
        let metadata = try manager.attributesOfItem(atPath: location.path)
        guard metadata[.type] as? FileAttributeType == .typeRegular,
              (metadata[.size] as? Int ?? Int.max) < 8_000_000 else { throw AgentError.storage }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: location))
        guard archive.version == 1, archive.jobs.count <= 64,
              Set(archive.jobs.map(\.id)).count == archive.jobs.count,
              archive.jobs.allSatisfy({
                  (0..<Int.max).contains($0.runs) && (0...96).contains($0.windowRuns)
                  && (0..<Int.max).contains($0.consecutiveFailures)
                  && $0.prompt.utf8.count <= 9600 && $0.report.utf8.count <= 32_000
                  && $0.steps.count <= 30
                  && ($0.kind == .workflow
                      ? ($0.trigger == .once && $0.workflow.map { ProjectWorkflow.valid($0, allowCode: true) } == true
                         && ProjectWorkflow.validGoal($0.prompt))
                      : $0.workflow == nil)
              }) else { throw AgentError.storage }
        return archive.jobs
    }

    func save(_ jobs: [AgentJob]) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: location.deletingLastPathComponent(),
                                    withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(Archive(version: 1, jobs: jobs))
        let temp = location.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard manager.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw AgentError.storage }
        defer { try? manager.removeItem(at: temp) }
        guard rename(temp.path, location.path) == 0 else { throw AgentError.storage }
    }
}
