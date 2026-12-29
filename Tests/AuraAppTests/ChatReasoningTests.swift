import AuraAI
import Foundation
import Testing
@testable import AuraApp

@MainActor struct ChatReasoningTests {
    @Test func autoToggleChangesOnlyPersistentPreferenceAndActualNextChatPayload() async throws {
        let folder = URL.temporaryDirectory.appending(path: "AuraReasoning-\(UUID())", directoryHint: .isDirectory)
        let domain = "AuraReasoning-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let session = Session(directory: folder, defaults: defaults)
        let baseline = try ReasoningSmokeFixture.settings(directory: folder, from: session.config)
        session.config = baseline
        let supports = await session.engine.supportsQwenReasoning(settings: session.config)
        #expect(supports && session.reasoningAvailability(qwenSupported: supports) == .available)
        session.request = "Черновик пользователя"
        let draft = session.request
        #expect(session.toggleChatReasoning(qwenSupported: supports))
        var wanted = baseline
        wanted.reasoning = true
        #expect(session.config == wanted && session.request == draft)
        #expect(Session.settings(defaults) == wanted)
        #expect(await ReasoningSmokeFixture.ask(session, expecting: ReasoningSmokeFixture.on))
        #expect(!session.answer.contains("internal reasoning"))
        #expect(session.toggleChatReasoning(qwenSupported: supports))
        #expect(session.config == baseline)
        #expect(await ReasoningSmokeFixture.ask(session, expecting: ReasoningSmokeFixture.off))
        #expect(Session.settings(defaults) == baseline)
        var broken = baseline
        broken.mlxModelPath += "/missing"
        #expect(await !session.engine.supportsQwenReasoning(settings: broken))
        broken.localModel = .apple
        #expect(await !session.engine.supportsQwenReasoning(settings: broken))
    }

    @Test func capabilityAndCloudGateDoNotChangeModelOrStoredPreference() async throws {
        let folder = URL.temporaryDirectory.appending(path: "AuraReasoningGate-\(UUID())", directoryHint: .isDirectory)
        let domain = "AuraReasoningGate-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let session = Session(directory: folder, defaults: defaults)
        session.config.reasoning = true
        session.config.localModel = .automatic
        session.config.mode = .hybrid
        #expect(session.reasoningAvailability(qwenSupported: nil) == .checking)
        #expect(session.reasoningAvailability(qwenSupported: false) == .unsupported)
        #expect(!session.toggleChatReasoning(qwenSupported: false))
        #expect(session.config.reasoning == true)
        session.config.mode = .cloud
        #expect(session.reasoningAvailability(qwenSupported: true) == .cloud)
        #expect(!session.toggleChatReasoning(qwenSupported: true))
        session.privateMode = true
        #expect(session.reasoningAvailability(qwenSupported: true) == .available)
        #expect(session.toggleChatReasoning(qwenSupported: true))
        #expect(session.config.mode == .cloud && session.config.localModel == .automatic && session.config.reasoning == false)
        session.busy = true
        #expect(session.reasoningAvailability(qwenSupported: true) == .busy && !session.toggleChatReasoning(qwenSupported: true))
        session.cancel()
        session.config.localModel = .apple
        #expect(session.reasoningAvailability(qwenSupported: true) == .unsupported)
    }
}
