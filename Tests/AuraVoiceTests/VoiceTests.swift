import Foundation
import Testing
@testable import AuraVoice

struct VoiceTests {
    @Test func delayedAuthorizationCannotRestartCancelledCapture() {
        var lifetime = CaptureLifecycle()
        let first = lifetime.begin()
        lifetime.end()
        let rejectedFirst = lifetime.activate(first)
        #expect(!rejectedFirst)
        #expect(!lifetime.acceptsResult(first))

        let second = lifetime.begin()
        let staleActivation = lifetime.activate(first)
        let currentActivation = lifetime.activate(second)
        #expect(!staleActivation)
        #expect(currentActivation)
        #expect(lifetime.acceptsResult(second))
    }

    @Test func finishPreservesFinalResultWithoutRestartingInput() {
        var lifetime = CaptureLifecycle()
        let id = lifetime.begin()
        let beforePermission = lifetime.finish()
        #expect(beforePermission == nil)
        let activated = lifetime.activate(id)
        #expect(activated)
        let finalizing = lifetime.finish()
        #expect(finalizing == id)
        #expect(lifetime.acceptsResult(id))
        let rejectedRestart = lifetime.activate(id)
        let duplicateFinish = lifetime.finish()
        #expect(!rejectedRestart)
        #expect(duplicateFinish == nil)
        lifetime.end()
        #expect(!lifetime.acceptsResult(id))
        #expect(lifetime.token == nil)
    }

    @Test func dictationPreservesExistingTextAndReplacesPartialOnly() {
        var russianDraft = DictationDraft("Запиши:")
        let partial = russianDraft.merge("привет", current: "Запиши:")
        let final = russianDraft.merge("привет мир", current: "Запиши: привет")
        let edited = russianDraft.merge("привет всем", current: "Запиши: привет мир!")
        #expect(partial == "Запиши: привет")
        #expect(final == "Запиши: привет мир")
        #expect(edited == nil)
        var englishDraft = DictationDraft("Hello\n")
        let english = englishDraft.merge("world", current: "Hello\n")
        #expect(english == "Hello\nworld")
        var empty = DictationDraft("")
        let initial = empty.merge("test", current: "")
        #expect(initial == "test")
    }

    @MainActor @Test func clampsRateAndStartsIdleWithoutMicrophonePermission() async {
        #expect(Voice.speechRate(0) == 0.3)
        #expect(Voice.speechRate(1) == 0.65)
        #expect(Voice.speechRate(.nan) == 0.48)
        let voice = Voice()
        #expect(!voice.captureActive)
        #expect(!voice.listening)
        #expect(!voice.speaking)
        voice.start(language: "ru-RU", mode: .pushToTalk, update: { _ in
            Issue.record("A cancelled start returned a result.")
        }, failure: { _ in
            Issue.record("A cancelled start requested access or returned an error.")
        })
        // Synchronous key-up before the async work gets to the MainActor.
        #expect(voice.starting)
        voice.finish()
        #expect(!voice.captureActive)
        #expect(!voice.finishing)
        #expect(!voice.listening)
        // Give any stale startup task a turn on the executor: it must exit
        // without starting authorization or restoring capture.
        await Task.yield()
        #expect(!voice.captureActive)
        voice.stop()
    }
}
