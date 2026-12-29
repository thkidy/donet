import Foundation
import Testing
@testable import AuraVoice

@MainActor private final class MockPermissions: VoicePermissionSource {
    var statuses: [VoicePermissionKind: VoicePermissionState]
    var responses: [VoicePermissionKind: VoicePermissionState] = [:]
    var calls: [VoicePermissionKind] = []
    var checks: [VoicePermissionKind] = []
    var held = false
    var continuation: CheckedContinuation<VoicePermissionState, Never>?
    var afterRequest: ((VoicePermissionKind) -> Void)?
    init(mic: VoicePermissionState, speech: VoicePermissionState) {
        statuses = [.microphone: mic, .speechRecognition: speech]
    }
    func state(_ kind: VoicePermissionKind) -> VoicePermissionState {
        checks.append(kind)
        return statuses[kind] ?? .unknown
    }
    func request(_ kind: VoicePermissionKind) async -> VoicePermissionState {
        calls.append(kind)
        let answer: VoicePermissionState
        if held { answer = await withCheckedContinuation { continuation = $0 } }
        else { answer = responses[kind] ?? .notDetermined }
        statuses[kind] = answer
        afterRequest?(kind)
        return answer
    }
    func resolve(_ value: VoicePermissionState) {
        let pending = continuation; continuation = nil
        pending?.resume(returning: value)
    }
}

@MainActor struct VoicePermissionTests {
    @Test func existingGrantsDoNotPromptAndFirstTimeRequestsAreSequential() async {
        let allowed = MockPermissions(mic: .authorized, speech: .authorized)
        var busy: [VoicePermissionKind?] = []
        let approved = await VoicePermissionFlow.authorize(source: allowed, active: { true }, waiting: { busy.append($0) })
        #expect(approved == .ready && allowed.calls.isEmpty && busy.isEmpty)

        let first = MockPermissions(mic: .notDetermined, speech: .notDetermined)
        first.responses = [.microphone: .authorized, .speechRecognition: .authorized]
        let result = await VoicePermissionFlow.authorize(source: first, active: { true }, waiting: { busy.append($0) })
        #expect(result == .ready && first.calls == [.microphone,.speechRecognition])
        #expect(busy == [.microphone,nil,.speechRecognition,nil])
    }

    @Test func denialRestrictionAndUnresolvedPromptStopTheSequence() async {
        for denied: VoicePermissionState in [.denied,.restricted,.unknown] {
            let mic = MockPermissions(mic: denied, speech: .notDetermined)
            #expect(await VoicePermissionFlow.authorize(source: mic, active: { true }, waiting: { _ in }) ==
                .blocked(.init(kind: .microphone, state: denied)))
            #expect(mic.calls.isEmpty && mic.checks == [.microphone])
            let speech = MockPermissions(mic: .authorized, speech: denied)
            #expect(await VoicePermissionFlow.authorize(source: speech, active: { true }, waiting: { _ in }) ==
                .blocked(.init(kind: .speechRecognition, state: denied)))
            #expect(speech.calls.isEmpty)
        }
        let first = MockPermissions(mic: .notDetermined, speech: .notDetermined)
        first.responses[.microphone] = .denied
        #expect(await VoicePermissionFlow.authorize(source: first, active: { true }, waiting: { _ in }) ==
            .blocked(.init(kind: .microphone, state: .denied)))
        #expect(first.calls == [.microphone])
        let unresolved = MockPermissions(mic: .authorized, speech: .notDetermined)
        #expect(await VoicePermissionFlow.authorize(source: unresolved, active: { true }, waiting: { _ in }) ==
            .blocked(.init(kind: .speechRecognition, state: .notDetermined)))
        #expect(unresolved.calls == [.speechRecognition])
    }

    @Test func revocationDuringPromptIsCheckedAgainBeforeCapture() async {
        let probe = MockPermissions(mic: .authorized, speech: .notDetermined)
        probe.responses[.speechRecognition] = .authorized
        probe.afterRequest = { _ in probe.statuses[.microphone] = .denied }
        #expect(await VoicePermissionFlow.authorize(source: probe, active: { true }, waiting: { _ in }) ==
            .blocked(.init(kind: .microphone,state: .denied)))
    }

    @Test func actualDictationEntryBlocksWithoutRecordingAndNoStartupProbe() async throws {
        let fake = MockPermissions(mic: .denied, speech: .notDetermined)
        let voice = Voice(permissionSource: fake)
        #expect(fake.checks.isEmpty && !voice.captureActive && voice.pendingPermission == nil)
        var denied: VoicePermissionIssue?
        voice.start(language: "ru-RU", update: { _ in Issue.record("Unexpected audio") },
            permissionBlocked: { denied = $0 }, failure: { _ in Issue.record("Unexpected generic failure") })
        try await wait { denied != nil }
        #expect(denied == .init(kind: .microphone, state: .denied) && !voice.captureActive)
        #expect(fake.calls.isEmpty && fake.checks == [.microphone])
    }

    @Test func pendingPermissionCanBeCancelledAndLateGrantCannotContinue() async throws {
        let fake = MockPermissions(mic: .notDetermined, speech: .notDetermined)
        fake.held = true
        let voice = Voice(permissionSource: fake)
        voice.start(language: "ru-RU", update: { _ in Issue.record("Unexpected audio") },
            permissionBlocked: { _ in Issue.record("Cancelled request showed guidance") },
            failure: { _ in Issue.record("Cancelled request failed") })
        try await wait { fake.continuation != nil }
        #expect(voice.pendingPermission == .microphone && voice.starting)
        voice.stop()
        fake.resolve(.authorized)
        try await Task.sleep(for: .milliseconds(40))
        #expect(fake.calls == [.microphone] && !voice.captureActive && voice.pendingPermission == nil)
    }

    @Test func foregroundLostAfterGrantNeverStartsAudioAndWakeRestrictionEnds() async throws {
        // The user is not in AURA after authorization. Even a mocked grant
        // for both permissions must fail before constructing the audio engine.
        let fake = MockPermissions(mic: .authorized, speech: .authorized)
        let voice = Voice(permissionSource: fake)
        var error: String?
        voice.start(language: "ru-RU", update: { _ in Issue.record("Unexpected audio") },
            mayStartCapture: { false }, failure: { error = $0 })
        try await wait { error != nil }
        #expect(error?.contains("Вернитесь в Donet") == true && !voice.captureActive)
        #expect(fake.calls.isEmpty)

        fake.statuses[.speechRecognition] = .restricted
        var ended = 0, blocked: VoicePermissionIssue?
        voice.armWakePhrase(language: "ru-RU", activated: { Issue.record("Unexpected wake") },
            ended: { ended += 1 }, permissionBlocked: { blocked = $0 }, failure: { _ in Issue.record("Unexpected failure") })
        try await wait { blocked != nil }
        #expect(ended == 1 && !voice.awaitingWakePhrase && !voice.captureActive)
        #expect(blocked == .init(kind: .speechRecognition, state: .restricted))
    }

    @Test func grantedPermissionsButUnavailableMicrophoneIsReportedWithoutOpeningAudio() async throws {
        let fake = MockPermissions(mic: .authorized, speech: .authorized)
        var probes = 0, message: String?
        let voice = Voice(permissionSource: fake, audioInputAvailable: {
            probes += 1
            return false
        })
        #expect(probes == 0)
        voice.start(language: "ru-RU", update: { _ in Issue.record("Unexpected audio") },
                    mayStartCapture: { true }, failure: { message = $0 })
        try await wait { message != nil }
        #expect(probes == 1 && fake.calls.isEmpty && !voice.captureActive)
        #expect(message?.contains("Звук → Вход") == true)
    }

    @Test func automaticWakeMustNotPromptOrOpenAudio() async throws {
        let mock = MockPermissions(mic: .notDetermined, speech: .notDetermined)
        let voice = Voice(permissionSource: mock, audioInputAvailable: {
            Issue.record("Automatic unapproved wake touched input")
            return false
        })
        var issue: VoicePermissionIssue?
        voice.armWakePhrase(language: "ru-RU", activated: { Issue.record("Unexpected wake") }, ended: {},
                            requestPermissions: false, permissionBlocked: { issue = $0 },
                            failure: { _ in Issue.record("Unexpected generic failure") })
        try await wait { issue != nil }
        #expect(issue == .init(kind: .microphone, state: .notDetermined))
        #expect(mock.calls.isEmpty && !voice.captureActive && !voice.awaitingWakePhrase)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(predicate())
    }
}
