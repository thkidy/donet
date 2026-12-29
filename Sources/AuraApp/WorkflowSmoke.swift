import Foundation
import AuraAgent
import AuraTools

extension Session {
    /// Only called by --ui-test, using a transient app directory and an invented source file.
    func workflowSmoke(directory: URL, live: Bool) async -> String? {
        let project = directory.appending(path: "Workflow-\(UUID())", directoryHint: .isDirectory)
        let savedLevel = level
        let savedFolder = folder
        var jobID: UUID?
        defer {
            if let jobID { queue.remove(jobID) }
            folder = savedFolder
            level = savedLevel
            try? FileManager.default.removeItem(at: project)
        }
        do {
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try Data("let synthetic = 5\n".utf8).write(to: project.appending(path: "Fixture.swift"))
            let root = project.resolvingSymlinksInPath()
            folder = root
            level = .scoped
            let goal = "Count visible files and check Git statistics. Do not explain, build, or test."
            let draft: WorkflowDraft
            if live { draft = try await queue.proposeWorkflow(goal: goal, folder: root, allowCode: false) }
            else { draft = try queue.manualWorkflow(goal: goal, folder: root, actions: [.inventory,.diff], allowCode: false) }
            guard Set(draft.actions) == [.inventory,.diff], queue.jobs.isEmpty else {
                return "Unexpected actions: " + draft.actions.map(\.rawValue).joined(separator: ",")
            }
            do {
                _ = try queue.addWorkflow(draft, confirmed: false)
                return "Executed without consent"
            } catch { }
            guard queue.jobs.isEmpty else { return "Job exists before confirmation" }
            let id = try queue.addWorkflow(draft, confirmed: true); jobID = id
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while ContinuousClock.now < deadline,
                  let item = queue.jobs.first(where: { $0.id == id }), item.state == .queued || item.state == .running {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let result = queue.jobs.first(where: { $0.id == id }), result.state == .completed,
                  result.report.contains("Файлов в проекте — 1"), result.report.contains("В корне проекта нет Git"),
                  result.steps.filter({ $0.contains("Выполнено:") }).count == 2 else { return "Workflow did not verify both actions" }
            return nil
        } catch { return error.localizedDescription }
    }
}
