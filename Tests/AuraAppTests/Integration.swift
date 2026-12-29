import Foundation
import Testing
import AuraAI
import AuraMemory
@testable import AuraApp

@MainActor
struct AppIntegrationTests {
    @Test func privateModeDoesNotReloadPersistedMemory() async throws {
        let folder = URL.temporaryDirectory.appending(path: "AuraAppTest-\(UUID())", directoryHint: .isDirectory)
        let domain = "AuraAppTest-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let session = Session(directory: folder, defaults: defaults)
        let archive = try #require(session.archive)
        try await archive.save(Fact("Only synthetic test memory"))
        await session.refresh()
        #expect(session.facts.count == 1)
        session.privateMode = true
        #expect(session.facts.isEmpty && session.history.isEmpty && session.turns.isEmpty)
        await session.refresh()
        #expect(session.facts.isEmpty && session.history.isEmpty)
        session.privateMode = false
        await session.refresh()
        #expect(session.facts.count == 1)
    }

    @Test func localModeKeepsExplicitAttachmentUntilPrivacyReset() throws {
        let folder = URL.temporaryDirectory.appending(path: "AuraAppTest-\(UUID())", directoryHint: .isDirectory)
        let domain = "AuraAppTest-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let session = Session(directory: folder, defaults: defaults)
        let attachment = Data([137, 80, 78, 71, 13, 10, 26, 10, 0])
        session.image = attachment
        session.config.mode = .local
        #expect(session.config.localModel == .mlx && session.image == attachment)
        session.config.temperature = 0
        #expect(session.image == attachment)
        session.privateMode = true
        #expect(session.image == nil)
    }
}

extension AppIntegrationTests {
    @Test func codePatchPreviewCannotWriteBeforeConsent() async throws {
        let folder = URL.temporaryDirectory.appending(path: "AuraPatchUI-\(UUID())", directoryHint: .isDirectory)
        let domain = "AuraPatchUI-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let project = folder.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let source = project.appending(path: "Demo.swift")
        try Data("let answer = 4\n".utf8).write(to: source)
        // Deterministic local worker to exercise UI approval without loading model weights or contacting a provider.
        let binary = folder.appending(path: "llama-completion")
        let model = folder.appending(path: "fixture.gguf")
        let stub = #"""
        #!/bin/sh
        IFS= read -r first
        printf '%s' '{"find":"let answer = 4","replace":"let answer = 5"}'
        """#
        try Data(stub.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data("GGUF".utf8).write(to: model)
        let session = Session(directory: folder.appending(path: "app"), defaults: defaults)
        session.folder = project.standardizedFileURL.resolvingSymlinksInPath()
        session.level = .scoped
        session.config.mode = .local
        session.config.localModel = .llama
        session.config.llamaPath = binary.path
        session.config.ggufPath = model.path
        let wait = {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while session.busy && clock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        }
        session.request = "/patch Demo.swift | change the integer to 5"
        session.submit()
        await wait()
        #expect(!session.busy && session.issue.isEmpty)
        let preview = try #require(session.approval)
        #expect(preview.details.contains("let answer = 4") && preview.details.contains("let answer = 5"))
        #expect(try String(contentsOf: source, encoding: .utf8) == "let answer = 4\n")
        session.level = .safe
        #expect(session.approval == nil)
        #expect(try String(contentsOf: source, encoding: .utf8) == "let answer = 4\n")
        session.level = .scoped
        session.request = "/patch Demo.swift | change the integer to 5"
        session.submit()
        await wait()
        try #require(session.approval != nil)
        session.confirm()
        await wait()
        #expect(!session.busy && session.issue.isEmpty)
        #expect(try String(contentsOf: source, encoding: .utf8) == "let answer = 5\n")
        #expect(session.answer.contains("Код не запускался"))
        #expect(try await session.archive?.history().isEmpty == true)
    }
}

extension AppIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AURA_LIVE_PATCH"] == "1"))
    func liveMLXCodePatch() async throws {
        let folder = URL.temporaryDirectory.appending(path: "AuraLivePatch-\(UUID())", directoryHint: .isDirectory)
        let domain = "AuraLivePatch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let project = folder.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let source = project.appending(path: "Demo.swift")
        try Data("let answer = 4\nprint(answer)\n".utf8).write(to: source)
        let session = Session(directory: folder.appending(path: "app"), defaults: defaults)
        session.folder = project.standardizedFileURL.resolvingSymlinksInPath()
        session.level = .scoped
        session.config.mode = .local
        session.config.localModel = .mlx
        let clock = ContinuousClock()
        let start = clock.now
        session.request = "/patch Demo.swift | Change only the number 4 to 5 and preserve everything else."
        session.submit()
        while session.busy && clock.now < start + .seconds(245) {
            try? await Task.sleep(for: .milliseconds(80))
        }
        print("Live MLX code patch proposal time:", clock.now - start, "error:", session.issue)
        #expect(try String(contentsOf: source, encoding: .utf8) == "let answer = 4\nprint(answer)\n")
        let approval = try #require(session.approval, "Expected one local proposal: \(session.issue)")
        #expect(approval.details.contains("Demo.swift"))
        session.confirm()
        while session.busy && clock.now < start + .seconds(250) {
            try? await Task.sleep(for: .milliseconds(30))
        }
        #expect(session.issue.isEmpty && !session.busy)
        #expect(try String(contentsOf: source, encoding: .utf8) == "let answer = 5\nprint(answer)\n")
        #expect(try await session.archive?.history().isEmpty == true)
    }
}
