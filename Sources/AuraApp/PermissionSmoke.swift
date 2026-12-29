import Foundation
import AuraVoice
import AuraTools

/// Used only in --ui-test --ui-permissions. Never invokes a TCC API or opens Settings.
@MainActor final class PermissionSmokeProbe: VoicePermissionSource {
    var microphone: VoicePermissionState = .notDetermined
    var speech: VoicePermissionState = .notDetermined
    var checked: [VoicePermissionKind] = []
    var requested: [VoicePermissionKind] = []
    var opened: [URL] = []
    var audioInputChecks = 0
    func hasInput() -> Bool { audioInputChecks += 1; return false }
    func state(_ kind: VoicePermissionKind) -> VoicePermissionState {
        checked.append(kind)
        return kind == .microphone ? microphone : speech
    }
    func request(_ kind: VoicePermissionKind) async -> VoicePermissionState {
        requested.append(kind)
        if kind == .microphone { microphone = .denied; return .denied }
        speech = .restricted
        return .restricted
    }
    func open(_ url: URL) -> Bool { opened.append(url); return true }
}

extension Session {
    func permissionSmoke(_ probe: PermissionSmokeProbe) async -> String? {
        guard !voice.captureActive, probe.checked.isEmpty && probe.requested.isEmpty && probe.opened.isEmpty else {
            return "Permissions accessed at startup"
        }
        func waitForPane(_ pane: PrivacyPane) async -> Bool {
            let end = ContinuousClock.now.advanced(by: .seconds(3))
            while permissionGuidance?.pane != pane && ContinuousClock.now < end {
                try? await Task.sleep(for: .milliseconds(25))
            }
            return permissionGuidance?.pane == pane && !voice.captureActive
        }
        dictate()
        guard await waitForPane(.microphone), probe.requested == [.microphone],
              probe.opened == [PrivacyPane.microphone.urls[0]] else { return "Microphone request/routing failed" }
        dictate()
        guard await waitForPane(.microphone), probe.requested == [.microphone],
              probe.opened.count == 1 else { return "Repeated denied state prompted or navigated again" }
        openCurrentPermissionSettings()
        guard probe.opened.count == 2 && probe.opened.last == PrivacyPane.microphone.urls[0] else {
            return "Manual settings action failed"
        }
        probe.microphone = .authorized
        dictate()
        guard await waitForPane(.speechRecognition), probe.requested == [.microphone,.speechRecognition],
              probe.opened.last == PrivacyPane.speechRecognition.urls[0] else { return "Speech request/routing failed" }
        let before = probe.opened.count
        showToolFailure(ToolPermissionIssue.screenRecording)
        guard permissionGuidance?.pane == .screenRecording, probe.opened.count == before else {
            return "Screen permission action did not preserve original system prompt"
        }
        openCurrentPermissionSettings()
        guard probe.opened.last == PrivacyPane.screenRecording.urls[0] else { return "Screen pane routing failed" }
        showToolFailure(ToolPermissionIssue.accessibility)
        openCurrentPermissionSettings()
        guard probe.opened.last == PrivacyPane.accessibility.urls[0] else { return "Accessibility pane routing failed" }
        // Simulate a disconnected audio route after granted TCC. Use the
        // application's ordinary dictate action; no physical mic/API is used.
        probe.microphone = .authorized
        probe.speech = .authorized
        let originalFocus = canBeginDictation
        canBeginDictation = { true }
        defer { canBeginDictation = originalFocus }
        let count = probe.opened.count
        dictate()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while voice.captureActive && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard probe.audioInputChecks == 1, !voice.captureActive,
              issue.contains("Звук → Вход"), permissionGuidance == nil,
              probe.opened.count == count else { return "No-input diagnosis failed" }

        // An explicitly requested readiness probe is read-only. No asset
        // downloads, reservations, authorization prompts or audio recording.
        await voice.assets.check(language: "ru-RU")
        guard !voice.assets.installing, voice.assets.language == "ru-RU",
              !voice.assets.message.isEmpty else { return "Local dictation asset readiness failed" }
        print("Speech asset readiness:", voice.assets.message)
        return nil
    }
}
