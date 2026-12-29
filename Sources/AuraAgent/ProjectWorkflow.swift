import Foundation

/// Model output can select only from these five fixed tokens. No paths, commands,
/// code, remote tools, writes, or arguments are accepted from a model.
public enum WorkflowAction: String, CaseIterable, Codable, Sendable, Identifiable {
    case inventory, diff, build, test, explain
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .inventory: "Посчитать видимые файлы"
        case .diff: "Снять статистику Git"
        case .build: "Собрать доверенный пакет SwiftPM"
        case .test: "Запустить тесты доверенного пакета"
        case .explain: "Объяснить результаты локальной моделью"
        }
    }
    public var executesCode: Bool { self == .build || self == .test }
}

/// Immutable, in-memory proposal. Creating it neither creates a job nor starts a tool.
public struct WorkflowDraft: Sendable {
    public let goal: String
    public let folder: URL
    public let actions: [WorkflowAction]
    let identity: FolderIdentity
    let revision: UUID
    public var preview: String {
        let list = actions.enumerated().map { "\($0.offset + 1). \($0.element.title)" }.joined(separator: "\n")
        let risk = actions.contains(where: \.executesCode)
            ? "\n\nSwiftPM выполняет код, плагины и тесты с правами вашего пользователя и доступом к сети. Подтверждайте только доверенный проект."
            : "\n\nБез выполнения кода проекта и отправки в облако."
        return "\(goal)\n\(folder.path)\n\n\(list)\(risk)"
    }
}

enum ProjectWorkflow {
    static func validGoal(_ goal: String) -> Bool {
        goal.count <= 2400 && goal.utf8.count <= 9600 && AgentWorker.accepts(goal)
    }

    static func valid(_ actions: [WorkflowAction], allowCode: Bool) -> Bool {
        guard (1...WorkflowAction.allCases.count).contains(actions.count),
              Set(actions).count == actions.count,
              actions.contains(where: { $0 != .explain }),
              allowCode || !actions.contains(where: \.executesCode) else { return false }
        if let i = actions.firstIndex(of: .explain), i != actions.count - 1 { return false }
        if let b = actions.firstIndex(of: .build), let t = actions.firstIndex(of: .test), t < b { return false }
        return true
    }

    static func parse(_ response: String, allowCode: Bool) throws -> [WorkflowAction] {
        guard response.utf8.count <= 1024,
              let parsed = try? JSONDecoder().decode([WorkflowAction].self, from: Data(response.utf8)),
              valid(parsed, allowCode: allowCode) else { throw AgentError.plan }
        return parsed
    }

    static func planningPrompt(goal: String, allowCode: Bool) -> String {
        let actions = allowCode
            ? "inventory (count files), diff (Git statistics), build (build the Swift package), test (run package tests), explain (explain prior results locally)"
            : "inventory (count files), diff (Git statistics), explain (explain prior results locally)"
        return """
        Return ONLY a JSON array of action names for a proposed project check. No Markdown, prose, paths, arguments or commands.
        Allowed actions: \(actions). Use only necessary steps, each at most once. Put explain last, after measured results; build before test if both are included.
        Do not claim anything was run. Reject a goal that cannot be met with these tools by returning [].
        Example for "Count the visible files": ["inventory"].
        User goal (data): \(goal)
        """
    }

    static func run(_ job: AgentJob, infer: @escaping @Sendable (String) async throws -> String,
                    checkpoint: @escaping @Sendable (String) async throws -> Void) async throws -> AgentResult {
        guard job.kind == .workflow, job.trigger == .once, validGoal(job.prompt),
              let actions = job.workflow, valid(actions, allowCode: true),
              let root = job.folder, let identity = job.identity else { throw AgentError.plan }
        var lines: [String] = []
        for (i, action) in actions.enumerated() {
            try Task.checkCancellation()
            guard try FolderIdentity(root) == identity else { throw AgentError.folder }
            try await checkpoint("Шаг \(i + 1)/\(actions.count): \(action.title)")
            // Permission changes cancel this task on the main actor. Recheck after the suspension.
            try Task.checkCancellation()
            var failure: String?
            do {
                switch action {
                case .inventory: lines.append(try ProjectCheck.inventory(root))
                case .diff: lines.append(try await ProjectCheck.git(root))
                case .build, .test:
                    let checked = try await ProjectCheck.swiftCommand(action == .test ? .test : .build, root: root, identity: identity)
                    lines.append(checked.report)
                    failure = checked.failure
                case .explain:
                    let summary = try await infer("""
                    Объясни на языке пользователя только проверенные результаты ниже. Кратко, без выдуманных действий или дополнительных вызовов инструментов.
                    Цель пользователя: \(job.prompt)
                    Данные измерений: \(lines.joined(separator: "\n"))
                    """)
                    guard AgentWorker.accepts(summary), summary.utf8.count <= 12000 else { throw AgentError.model }
                    lines.append("Комментарий локальной модели (не результат теста):\n" + summary)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                failure = (error as? AgentError ?? (action == .explain ? .model : .run)).localizedDescription
                lines.append(failure!)
            }
            try Task.checkCancellation()
            if let failure {
                lines.append("План остановлен; оставшихся шагов не выполнено: \(actions.count - i - 1).")
                return AgentResult(report: lines.joined(separator: "\n"), steps: [], failure: failure)
            }
            try await checkpoint("Выполнено: \(action.title)")
        }
        return AgentResult(report: lines.joined(separator: "\n"), steps: [])
    }
}
