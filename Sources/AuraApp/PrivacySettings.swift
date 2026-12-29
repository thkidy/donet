import AppKit
import AuraVoice
import AuraTools

enum PrivacyPane: String, Equatable, CaseIterable {
    case microphone = "Privacy_Microphone"
    case speechRecognition = "Privacy_SpeechRecognition"
    case screenRecording = "Privacy_ScreenCapture"
    case accessibility = "Privacy_Accessibility"

    init(_ kind: VoicePermissionKind) {
        self = kind == .microphone ? .microphone : .speechRecognition
    }
    init(_ kind: ToolPermissionIssue) {
        self = kind == .screenRecording ? .screenRecording : .accessibility
    }
    var title: String {
        switch self {
        case .microphone: "Микрофон"
        case .speechRecognition: "Распознавание речи"
        case .screenRecording: "Запись экрана и системного звука"
        case .accessibility: "Универсальный доступ"
        }
    }
    var breadcrumb: String { "Системные настройки → Конфиденциальность и безопасность → \(title)" }

    /// Modern extension ID and reveal anchors verified in the installed Apple
    /// settings extension on macOS 27. No documented guarantee of future routing.
    var urls: [URL] {
        [
            URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(rawValue)")!,
            URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")!
        ]
    }
    @MainActor func open(using opener: (URL) -> Bool) -> Bool {
        urls.contains(where: opener)
    }
}

struct PermissionGuidance: Equatable {
    let pane: PrivacyPane
    let message: String
}

extension Session {
    /// Called only following an explicit attempt to use a protected feature.
    func showVoicePermission(_ issue: VoicePermissionIssue, autoOpen: Bool = true) {
        presentPermission(.init(pane: PrivacyPane(issue.kind), message: issue.message), autoOpen: autoOpen)
    }

    func showToolFailure(_ error: any Error) {
        if let permission = error as? ToolPermissionIssue {
            // AX prompting is asynchronous; screen APIs likewise do not reveal
            // whether the original alert is still awaiting a user. Do not cover it.
            presentPermission(.init(pane: PrivacyPane(permission), message: permission.localizedDescription), autoOpen: false)
        } else { fail(error.localizedDescription) }
    }

    private func presentPermission(_ guidance: PermissionGuidance, autoOpen: Bool) {
        fail(guidance.message)
        permissionGuidance = guidance
        if autoOpen && automaticallyOpenedPanes.insert(guidance.pane).inserted {
            navigateToPrivacyPane(guidance)
        }
        resize?()
    }

    /// An explicit button is available while a system prompt is outstanding or
    /// after denial. Stopping first prevents a late grant from starting capture.
    func openCurrentPermissionSettings() {
        if let kind = voice.pendingPermission {
            voice.stop()
            let issue = VoicePermissionIssue(kind: kind, state: .notDetermined)
            showVoicePermission(issue, autoOpen: false)
        }
        guard let guidance = permissionGuidance else { return }
        voice.stop()
        automaticallyOpenedPanes.insert(guidance.pane)
        navigateToPrivacyPane(guidance)
    }

    private func navigateToPrivacyPane(_ guidance: PermissionGuidance) {
        if !guidance.pane.open(using: settingsOpener) {
            issue = guidance.message + "\nНе удалось автоматически открыть раздел. Перейдите вручную: \(guidance.pane.breadcrumb)."
        } else {
            issue = guidance.message + "\nПосле изменения вернитесь в Donet и повторите действие. При необходимости полностью перезапустите Donet."
        }
        resize?()
    }
}
