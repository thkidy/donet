import Foundation
import Testing
import AuraVoice
import AuraTools
@testable import AuraApp

@MainActor private final class AppPermissionMock: VoicePermissionSource {
    var mic: VoicePermissionState = .denied
    var speech: VoicePermissionState = .notDetermined
    var requests: [VoicePermissionKind] = []
    var stateChecks: [VoicePermissionKind] = []
    var response: VoicePermissionState = .denied
    var suspend = false
    var continuation: CheckedContinuation<VoicePermissionState, Never>?
    func state(_ kind: VoicePermissionKind) -> VoicePermissionState {
        stateChecks.append(kind)
        return kind == .microphone ? mic : speech
    }
    func request(_ kind: VoicePermissionKind) async -> VoicePermissionState {
        requests.append(kind)
        let result: VoicePermissionState
        if suspend { result = await withCheckedContinuation { continuation = $0 } }
        else { result = response }
        if kind == .microphone { mic = result } else { speech = result }
        return result
    }
    func complete(_ result: VoicePermissionState) {
        let pending = continuation; continuation = nil
        pending?.resume(returning: result)
    }
}

@MainActor struct PrivacySettingsTests {
    @Test func verifiedPaneRoutesAndLegacyFallback() {
        for pane in PrivacyPane.allCases {
            var opened: [URL] = []
            #expect(pane.open { url in opened.append(url); return true })
            #expect(opened.count == 1)
            #expect(opened.first?.absoluteString == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane.rawValue)")
            opened = []
            #expect(pane.open { url in opened.append(url); return opened.count == 2 })
            #expect(opened.map(\.absoluteString) == [
                "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane.rawValue)",
                "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)"
            ])
        }
    }

    @Test func realSessionDictateRouteOnlyOpensOnceAndSequentiallySelectsSpeech() async throws {
        let directory = URL.temporaryDirectory.appending(path: "AuraPermissions-\(UUID())", directoryHint: .isDirectory)
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: directory) }
        let mock = AppPermissionMock()
        var opened: [URL] = []
        let session = Session(directory: directory, defaults: defaults, voice: Voice(permissionSource: mock),
                              settingsOpener: { opened.append($0); return true })
        #expect(mock.stateChecks.isEmpty && opened.isEmpty)
        session.dictate()
        try await wait { session.permissionGuidance != nil }
        #expect(session.permissionGuidance?.pane == .microphone && !session.voice.captureActive)
        #expect(opened == [PrivacyPane.microphone.urls[0]])
        #expect(mock.requests.isEmpty && session.issue.contains("доступ выключен"))
        session.dictate()
        try await wait { session.permissionGuidance != nil }
        #expect(opened.count == 1 && !session.voice.captureActive)
        session.openCurrentPermissionSettings()
        #expect(opened == [PrivacyPane.microphone.urls[0], PrivacyPane.microphone.urls[0]])
        mock.mic = .authorized; mock.speech = .notDetermined; mock.response = .restricted
        session.dictate()
        try await wait { session.permissionGuidance?.pane == .speechRecognition }
        #expect(mock.requests == [.speechRecognition] && opened.last == PrivacyPane.speechRecognition.urls[0])
        #expect(session.issue.contains("ограничен") && !session.voice.captureActive)
    }

    @Test func pendingPromptButtonStopsBeforeOpeningAndToolErrorsUseTheirOwnPane() async throws {
        let directory = URL.temporaryDirectory.appending(path: "AuraPermissionPending-\(UUID())", directoryHint: .isDirectory)
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: directory) }
        let mock = AppPermissionMock(); mock.mic = .notDetermined; mock.suspend = true
        var opened: [URL] = []
        let session = Session(directory: directory, defaults: defaults, voice: Voice(permissionSource: mock),
            settingsOpener: { opened.append($0); return true })
        session.dictate()
        try await wait { session.voice.pendingPermission == .microphone && mock.continuation != nil }
        #expect(opened.isEmpty) // never replace an unanswered system prompt automatically
        session.openCurrentPermissionSettings()
        #expect(!session.voice.captureActive && session.permissionGuidance?.pane == .microphone)
        #expect(opened == [PrivacyPane.microphone.urls[0]])
        mock.complete(.authorized)
        try await Task.sleep(for: .milliseconds(40))
        #expect(mock.requests == [.microphone] && !session.voice.captureActive)
        for tool in [ToolPermissionIssue.screenRecording, .accessibility] {
            let count = opened.count
            session.showToolFailure(tool)
            let target = PrivacyPane(tool)
            #expect(session.permissionGuidance?.pane == target && opened.count == count)
            session.openCurrentPermissionSettings()
            #expect(opened.last == target.urls[0])
        }
        session.newThread()
        #expect(session.permissionGuidance == nil)
    }

    @Test func settingsOpenFailureKeepsManualBreadcrumb() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let name = UUID().uuidString, defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: directory) }
        var tried: [URL] = []
        let session = Session(directory: directory, defaults: defaults, settingsOpener: { tried.append($0); return false })
        session.showVoicePermission(.init(kind: .microphone,state: .notDetermined))
        #expect(tried == PrivacyPane.microphone.urls)
        #expect(session.issue.contains(PrivacyPane.microphone.breadcrumb) && session.issue.contains("вручную"))
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(predicate())
    }
}
