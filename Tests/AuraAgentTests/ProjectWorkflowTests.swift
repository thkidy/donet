import Foundation
import Testing
@testable import AuraAgent

@Suite struct ProjectWorkflowTests {
    @Test func parserRejectsInventedToolsAndArbitraryArguments() throws {
        #expect(try ProjectWorkflow.parse(#"["inventory","diff","explain"]"#, allowCode: false) == [.inventory, .diff, .explain])
        for value in [#"["shell"]"#, #"["inventory",{"command":"noop"}]"#, #"{"steps":["inventory"]}"#,
                      #"["diff","diff"]"#, #"["explain","inventory"]"#, #"["explain"]"#, #"["test","build"]"#,
                      #"["inventory","build"]"#, #"["inventory"] blah"#, "[]", "[]"+String(repeating: " ", count: 1100)] {
            #expect(throws: AgentError.self) { try ProjectWorkflow.parse(value, allowCode: false) }
        }
        #expect(throws: AgentError.self) { try ProjectWorkflow.parse(#"["test","build"]"#, allowCode: true) }
        #expect(try ProjectWorkflow.parse(#"["build","test"]"#, allowCode: true) == [.build, .test])
    }

    @Test @MainActor func localPlanRequiresPreviewAndExplicitApproval() async throws {
        let fixture = try AgentFixture(); defer { fixture.remove() }
        try fixture.write("Demo.swift", "SYNTHETIC_PRIVATE_MARKER")
        let queue = fixture.queue(level: 3, local: true) { input in
            #expect(!input.contains("SYNTHETIC_PRIVATE_MARKER"))
            #expect(!input.contains("Demo.swift"))
            if input.hasPrefix("Return ONLY") { return #"["inventory","diff","explain"]"# }
            #expect(input.contains("Файлов в проекте — 1"))
            return "Проверено три шага"
        }
        let draft = try await queue.proposeWorkflow(goal: "Проверь состояние проекта", folder: fixture.project, allowCode: false)
        #expect(queue.jobs.isEmpty && !queue.draftingWorkflow)
        #expect(draft.actions == [.inventory, .diff, .explain])
        #expect(draft.preview.contains(fixture.project.path))
        #expect(throws: AgentError.self) { try queue.addWorkflow(draft, confirmed: false) }
        #expect(throws: AgentError.self) { try queue.add(kind: .workflow, folder: fixture.project, allowExecution: true) }
        #expect(queue.jobs.isEmpty)
        _ = try queue.addWorkflow(draft, confirmed: true)
        try await eventually { queue.jobs.first?.state == .completed }
        let job = try #require(queue.jobs.first)
        #expect(job.report.contains("Файлов в проекте — 1") && job.report.contains("В корне проекта нет Git"))
        #expect(job.report.contains("Комментарий локальной модели") && !job.report.contains("SYNTHETIC_PRIVATE_MARKER"))
        #expect(job.steps.filter { $0.contains("Выполнено:") }.count == 3)
        #expect(try AgentStorage(directory: fixture.directory).load().first?.workflow == draft.actions)
        queue.runNow(job.id)
        #expect(queue.jobs.first?.runs == 1 && queue.errorMessage != nil)
    }

    @Test @MainActor func refusedToolsChangedScopeAndPrivateFailClosed() async throws {
        let fixture = try AgentFixture(); defer { fixture.remove() }
        let queue = fixture.queue(level: 3, local: true) { _ in #"["build"]"# }
        await #expect(throws: AgentError.self) { try await queue.proposeWorkflow(goal: "Посчитай файлы", folder: fixture.project, allowCode: false) }
        #expect(throws: AgentError.self) { try queue.manualWorkflow(goal: "Проверь", folder: fixture.project, actions: [.build], allowCode: true) }
        let old = try queue.manualWorkflow(goal: "Посчитай файлы", folder: fixture.project, actions: [.inventory], allowCode: false)
        queue.setAccess(level: 1, folder: fixture.project, localOnly: true)
        queue.setAccess(level: 3, folder: fixture.project, localOnly: true)
        #expect(throws: AgentError.self) { try queue.addWorkflow(old, confirmed: true) }
        let replaced = try queue.manualWorkflow(goal: "Проверь", folder: fixture.project, actions: [.diff], allowCode: false)
        try FileManager.default.moveItem(at: fixture.project, to: fixture.directory.appending(path: "original"))
        try FileManager.default.createDirectory(at: fixture.project, withIntermediateDirectories: true)
        #expect(throws: AgentError.self) { try queue.addWorkflow(replaced, confirmed: true) }
        #expect(queue.jobs.isEmpty)
    }

    @Test @MainActor func missingManifestStopsPlanBeforeTestOrInference() async throws {
        let fixture = try AgentFixture(); defer { fixture.remove() }
        let queue = fixture.queue(level: 3, local: false) { _ in Issue.record("An action after a failure was run"); return "No" }
        let draft = try queue.manualWorkflow(goal: "Собери и проверь пакет", folder: fixture.project,
            actions: [.inventory, .build, .test, .explain], allowCode: true)
        _ = try queue.addWorkflow(draft, confirmed: true)
        try await eventually { queue.jobs.first?.state == .failed }
        let job = try #require(queue.jobs.first)
        #expect(job.steps.filter { $0.contains("Выполнено:") }.count == 1)
        #expect(job.report.contains("Package.swift") && job.report.contains("не выполнено: 2"))
        #expect(job.steps.allSatisfy { !$0.contains("Шаг 3/") })
    }

    @Test @MainActor func oldQueuedPlansNeverRestartWithoutApproval() throws {
        let f = try AgentFixture(); defer { f.remove() }
        var job = AgentJob(id: UUID(), kind: .workflow, trigger: .once, prompt: "Проверь проект", folder: f.project,
                           start: .now, nextRun: .now, workflow: [.inventory], identity: try FolderIdentity(f.project))
        job.state = .queued
        try AgentStorage(directory: f.directory).save([job])
        let restored = f.queue(level: 3, local: true)
        #expect(restored.jobs.first?.state == .paused && restored.runningCount == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AURA_TEST_SWIFTPM"] == "1"))
    @MainActor func liveTrustedPackagePipeline() async throws {
        let f = try AgentFixture(); defer { f.remove() }
        try f.write("Package.swift", """
        // swift-tools-version: 6.2
        import PackageDescription
        let package = Package(name:"Fixture", platforms:[.macOS(.v26)],
            targets:[.target(name:"Sample"), .testTarget(name:"SampleTests", dependencies:["Sample"])])
        """)
        try f.write("Sources/Sample/Value.swift","public let answer = 5")
        try f.write("Tests/SampleTests/ValueTests.swift", """
        import Testing
        import Sample
        @Test func value() { #expect(answer == 5) }
        """)
        let queue = f.queue(level: 3, local: false)
        let draft = try queue.manualWorkflow(goal: "Собери и проверь мой пакет", folder: f.project,
            actions: [.inventory, .build, .test], allowCode: true)
        _ = try queue.addWorkflow(draft, confirmed: true)
        try await eventually(.seconds(120)) { [.completed,.failed].contains(queue.jobs.first?.state) }
        let job = try #require(queue.jobs.first)
        #expect(job.state == .completed, "\(job.report)")
        #expect(job.report.contains("swift build завершилась успешно") && job.report.contains("swift test завершилась успешно"))
        #expect(job.steps.filter { $0.contains("Выполнено:") }.count == 3)
    }
}
