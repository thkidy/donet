import Foundation
import Testing
@testable import AuraVoice

struct WakePhraseTests {
    @Test func recognisesOnlyIsolatedNameInEitherLanguage() {
        for expected in ["Донет", "ДОНЕТ", " Донет!\n", "«донет»", "Donet.", "DONET"] {
            #expect(WakePhrase.matches(expected), "expected a match: \(expected)")
        }
        for unexpected in ["", "Доне", "Донец", "донета", "Привет, Донет",
                           "Донет открой файл", "donet assistant", "done", "donet-donet",
                           "Аура", "Aura", String(repeating: ".", count: 80) + "Donet"] {
            #expect(!WakePhrase.matches(unexpected), "must not match: \(unexpected)")
        }
        #expect(!WakePhrase.matches(nil))
    }

    @Test func failedAndStaleResultsNeverActivate() {
        #expect(WakePhrase.decision(active: false, matched: true, isFinal: true, failed: false) == .ignore)
        #expect(WakePhrase.decision(active: true, matched: true, isFinal: false, failed: true) == .fail)
        #expect(WakePhrase.decision(active: true, matched: false, isFinal: false, failed: false) == .ignore)
        #expect(WakePhrase.decision(active: true, matched: false, isFinal: true, failed: false) == .end)
        #expect(WakePhrase.decision(active: true, matched: true, isFinal: false, failed: false) == .activate)
        #expect(WakePhrase.decision(active: true, matched: true, isFinal: true, failed: false) == .activate)
    }

    @MainActor @Test func defaultOffAndExplicitArmCanBeCancelledBeforePermissions() async {
        let voice = Voice()
        var ended = 0
        #expect(!voice.captureActive)
        #expect(!voice.awaitingWakePhrase)

        voice.armWakePhrase(language: "ru-RU", activated: {
            Issue.record("Cancelled wake must not activate")
        }, ended: {
            ended += 1
        }, failure: { _ in Issue.record("Cancelled wake must not request TCC or fail") })

        #expect(voice.awaitingWakePhrase)
        #expect(voice.starting)
        voice.stop()
        voice.stop() // idempotent
        #expect(ended == 1)
        #expect(!voice.captureActive && !voice.awaitingWakePhrase)
        await Task.yield()
        #expect(!voice.captureActive && !voice.awaitingWakePhrase)
        #expect(ended == 1)
    }

    @MainActor @Test func wakingAndDictationNeverOverlap() async {
        let voice = Voice()
        var ended = 0
        voice.armWakePhrase(language: "en-US", activated: {
            Issue.record("Superseded wake must not activate")
        }, ended: { ended += 1 }, failure: { _ in Issue.record("Late wake failure") })
        voice.start(language: "en-US", mode: .pushToTalk, update: { _ in
            Issue.record("Cancelled dictation must not update")
        }, failure: { _ in Issue.record("Cancelled dictation must not request TCC or fail") })
        #expect(ended == 1)
        #expect(!voice.awaitingWakePhrase)
        #expect(voice.starting)
        voice.finish()
        await Task.yield()
        #expect(!voice.captureActive && !voice.awaitingWakePhrase)
        #expect(ended == 1)
    }
}
