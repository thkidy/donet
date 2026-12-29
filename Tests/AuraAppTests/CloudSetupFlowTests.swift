import Foundation
import Synchronization
import Testing
@testable import AuraAI
@testable import AuraApp

final class EphemeralTestVault: KeyVault {
    let values = Mutex([String: String]())
    let reads = Mutex(0)
    func contains(_ settings: AISettings) -> Bool {
        guard let scope = try? MacKeychain().account(settings) else { return false }
        return values.withLock { $0[scope] != nil }
    }
    func read(_ settings: AISettings) throws -> String {
        let scope = try MacKeychain().account(settings)
        reads.withLock { $0 += 1 }
        guard let value = values.withLock({ $0[scope] }) else { throw AIError.key }
        return value
    }
    func save(_ key: String, for settings: AISettings) throws {
        let scope = try MacKeychain().account(settings)
        values.withLock { $0[scope] = key.isEmpty ? nil : key }
    }
}

final class InProcessProvider: CloudInference {
    // Only these locally generated fixture inputs are accepted; the test has no network transport.
    let calls = Mutex(0)
    let denied: Int?
    init(denied: Int? = nil) { self.denied = denied }
    func run(prompt: String, settings: AISettings, key: String, image: Data?,
             emit: @Sendable (String) throws -> Void) async throws -> AIUsage? {
        calls.withLock { $0 += 1 }
        guard prompt == "Ответь одним словом: привет.", key == "fixture-second", image == nil else {
            throw AIError("Unexpected fixture input")
        }
        if let denied { throw CloudStatus(code: denied) }
        try emit("Привет!")
        return AIUsage(input: 8, output: 3, settings: settings)
    }
}

@MainActor struct CloudSetupFlowTests {
    private func setup(_ defaults: UserDefaults, _ root: URL, _ provider: InProcessProvider, _ vault: EphemeralTestVault) -> Session {
        let runtime = Runtime(device: { Machine() }, online: { true }, appleAvailable: { _ in false })
        let engine = AIEngine(keys: vault, budget: Budget(directory: root), cloud: provider, runtime: runtime)
        let state = Session(directory: root, defaults: defaults, engine: engine)
        state.config.mode = .cloud
        state.config.mlxPythonPath = root.appending(path: "missing-python").path
        state.config.mlxModelPath = root.appending(path: "missing-model").path
        state.page = .models
        return state
    }
    private func settle(_ s: Session) async throws {
        for _ in 0..<200 {
            if !s.busy { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        Issue.record("Fixture session did not settle")
    }

    @Test func blankPasteCannotDeleteAndEndpointChangesCannotReuseKey() async throws {
        let id = "DonetBYOK-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id)), root = URL.temporaryDirectory.appending(path: id)
        defer { defaults.removePersistentDomain(forName: id); try? FileManager.default.removeItem(at: root) }
        let vault = EphemeralTestVault(), provider = InProcessProvider()
        let s = setup(defaults, root, provider, vault)
        s.config.provider = .compatible
        s.config.endpoint = "https://one.example/v1/chat/completions"
        let target = s.config
        try await s.engine.saveKey(" fixture-first \n", settings: target)
        for invalid in ["", " \r\n\t", "two pieces", "fixture\u{200D}token"] {
            await #expect(throws: AIError.self) { try await s.engine.saveKey(invalid, settings: target) }
            #expect(await s.engine.keyPresence(settings: target) == .saved)
        }
        try await s.engine.saveKey("fixture-second", settings: target)
        s.config.endpoint = "https://two.example/v1/chat/completions"
        #expect(await s.engine.keyPresence(settings: s.config) == .missing)
        #expect(await s.engine.keyPresence(settings: target) == .saved)
        // A missing key in explicit Cloud is reported, not disguised as missing MLX.
        let plan = await s.engine.plan(prompt: "привет", settings: s.config)
        #expect(!plan.available && plan.reason.contains("ключ API") && !plan.reason.contains("MLX"))
        try await s.engine.removeKey(settings: s.config)
        #expect(await s.engine.keyPresence(settings: target) == .saved)
        try await s.engine.removeKey(settings: target)
        #expect(await s.engine.keyPresence(settings: target) == .missing)
        #expect(vault.reads.withLock { $0 } == 0 && provider.calls.withLock { $0 } == 0)
    }

    @Test func sampleIsOnlyADraftThenSendRequiresExactConsent() async throws {
        for kind in AIProvider.allCases {
            let id = "DonetCloudFlow-" + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: id)), root = URL.temporaryDirectory.appending(path: id)
            defer { defaults.removePersistentDomain(forName: id); try? FileManager.default.removeItem(at: root) }
            let vault = EphemeralTestVault(), provider = InProcessProvider()
            let s = setup(defaults, root, provider, vault)
            s.config.provider = kind
            s.config.endpoint = "https://fixture.example/v1/chat/completions"
            s.config.model = "test-chat"
            try await s.engine.saveKey("fixture-second", settings: s.config)
            #expect(CloudSetupGuide.openExample(s))
            #expect(s.page == .chats && s.request == "Ответь одним словом: привет.")
            #expect(!s.busy && s.approval == nil)
            s.submit(); try await settle(s)
            let preview = try #require(s.approval)
            #expect(preview.details.contains(s.request.isEmpty ? s.question : s.request))
            #expect(preview.details.contains(s.config.cloudURL!.absoluteString) && preview.details.contains("test-chat"))
            #expect(!preview.details.contains("fixture-second") && provider.calls.withLock { $0 } == 0 && vault.reads.withLock { $0 } == 0)
            s.cancel(); s.newThread()
            #expect(provider.calls.withLock { $0 } == 0)
            #expect(CloudSetupGuide.openExample(s))
            s.submit(); try await settle(s); try #require(s.approval != nil)
            s.confirm(); try await settle(s)
            #expect(s.answer == "Привет!" && s.issue.isEmpty && provider.calls.withLock { $0 } == 1)
            let archive = try #require(s.archive)
            let export = try await archive.export()
            #expect(!String(decoding: export, as: UTF8.self).contains("fixture-second"))
            let persisted = try #require(defaults.data(forKey: "AI"))
            #expect(!String(decoding: persisted, as: UTF8.self).contains("fixture-second"))
        }
    }

    @Test func noDraftOverwriteOrUnsolicitedSendFromConnectionExample() async throws {
        let id = "DonetDraft-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id)), root = URL.temporaryDirectory.appending(path: id)
        defer { defaults.removePersistentDomain(forName: id); try? FileManager.default.removeItem(at: root) }
        let vault = EphemeralTestVault(), provider = InProcessProvider()
        let s = setup(defaults, root, provider, vault)
        s.request = "черновик"
        #expect(!CloudSetupGuide.openExample(s) && s.request == "черновик")
        s.request = ""; s.image = Data([0x01]); #expect(!CloudSetupGuide.openExample(s))
        s.image = nil; s.webSearchEnabled = true; #expect(!CloudSetupGuide.openExample(s))
        s.webSearchEnabled = false; s.webAutoSearchEnabled = true; #expect(!CloudSetupGuide.openExample(s))
        s.webAutoSearchEnabled = false; s.privateMode = true; #expect(!CloudSetupGuide.openExample(s))
        s.privateMode = false; s.config.mode = .local; #expect(!CloudSetupGuide.openExample(s))
        #expect(provider.calls.withLock { $0 } == 0 && vault.reads.withLock { $0 } == 0)
    }

    @Test func cloudFailureShowsItsCauseInsteadOfSwitchingToAnotherModel() async throws {
        for code in [401, 403, 429] {
            let id = "DonetCloudDenial-" + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: id)), root = URL.temporaryDirectory.appending(path: id)
            defer { defaults.removePersistentDomain(forName: id); try? FileManager.default.removeItem(at: root) }
            let vault = EphemeralTestVault(), provider = InProcessProvider(denied: code)
            let s = setup(defaults, root, provider, vault)
            try await s.engine.saveKey("fixture-second", settings: s.config)
            #expect(CloudSetupGuide.openExample(s))
            s.submit(); try await settle(s); try #require(s.approval != nil)
            s.confirm(); try await settle(s)
            #expect(s.issue.contains(code == 429 ? "лимит" : "HTTP \(code)") && s.answer.isEmpty)
            #expect(s.request == "Ответь одним словом: привет." && provider.calls.withLock { $0 } == 1)
            #expect(!s.issue.contains("fixture-second") && !s.issue.contains("MLX"))
        }
    }

    @Test func baseURLCompletionIsExplicitAndDoesNotFixInvalidOrSecretURLs() {
        var s = AISettings(); s.provider = .compatible
        for base in ["https://api.example/v1", "https://api.example/v1/"] {
            s.endpoint = base
            #expect(CloudSetupGuide.completionEndpoint(s) == "https://api.example/v1/chat/completions")
            #expect(s.endpoint == base)
        }
        for invalid in ["https://api.example", "https://api.example/v1?token=abc", "http://api.example/v1", "https://api.example/custom"] {
            s.endpoint = invalid; #expect(CloudSetupGuide.completionEndpoint(s) == nil)
        }
    }
}
