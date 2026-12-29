import AVFoundation
import Foundation
import Speech

public enum VoicePermissionKind: String, Sendable, Equatable, CaseIterable {
    case microphone, speechRecognition
    public var title: String {
        switch self {
        case .microphone: "Микрофон"
        case .speechRecognition: "Распознавание речи"
        }
    }
}

public enum VoicePermissionState: Sendable, Equatable {
    case notDetermined, authorized, denied, restricted, unknown
}

/// A denied request is different from a prompt that has not yet resolved.
public struct VoicePermissionIssue: LocalizedError, Sendable, Equatable {
    public let kind: VoicePermissionKind
    public let state: VoicePermissionState
    public init(kind: VoicePermissionKind, state: VoicePermissionState) {
        self.kind = kind
        self.state = state
    }
    public var message: String {
        let path = "Системные настройки → Конфиденциальность и безопасность → \(kind.title)"
        return switch state {
        case .denied:
            "\(kind.title): доступ выключен для Donet. Включите Donet в разделе «\(path)», затем снова нажмите микрофон."
        case .restricted:
            "\(kind.title): доступ ограничен macOS (например, администратором или родительским контролем). Проверьте «\(path)». Donet не может снять ограничение."
        case .notDetermined:
            "\(kind.title): macOS пока не подтвердила доступ. Если системное окно не появилось, откройте «\(path)» и разрешите Donet."
        case .unknown:
            "\(kind.title): macOS не сообщила доступный статус. Проверьте «\(path)» и перезапустите Donet при необходимости."
        case .authorized:
            "\(kind.title): разрешение доступно."
        }
    }
    public var errorDescription: String? { message }
}

/// Injectable for permission tests. Production implementation calls only the
/// supported authorization APIs; it never manipulates the system's TCC database.
@MainActor public protocol VoicePermissionSource: Sendable {
    func state(_ kind: VoicePermissionKind) -> VoicePermissionState
    func request(_ kind: VoicePermissionKind) async -> VoicePermissionState
}

@MainActor struct SystemVoicePermissionSource: VoicePermissionSource {
    private func microphone(_ state: AVAuthorizationStatus) -> VoicePermissionState {
        switch state {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .unknown
        }
    }
    private func speech(_ state: SFSpeechRecognizerAuthorizationStatus) -> VoicePermissionState {
        switch state {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .unknown
        }
    }
    func state(_ kind: VoicePermissionKind) -> VoicePermissionState {
        switch kind {
        case .microphone: microphone(AVCaptureDevice.authorizationStatus(for: .audio))
        case .speechRecognition: speech(SFSpeechRecognizer.authorizationStatus())
        }
    }
    func request(_ kind: VoicePermissionKind) async -> VoicePermissionState {
        // A status may have changed in Settings while awaiting a preceding
        // permission. Only the not-determined state may request a prompt.
        let current = state(kind)
        guard current == .notDetermined else { return current }
        switch kind {
        case .microphone:
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            return state(kind)
        case .speechRecognition:
            let result = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { value in continuation.resume(returning: value) }
            }
            return speech(result)
        }
    }
}

public enum VoicePermissionOutcome: Equatable, Sendable {
    case ready, blocked(VoicePermissionIssue), cancelled
}

@MainActor enum VoicePermissionFlow {
    /// Never request the second permission before the first is granted. The
    /// lifecycle token is checked after each await; late callbacks cannot record.
    static func authorize(
        source: any VoicePermissionSource,
        requestIfNeeded: Bool = true,
        active: () -> Bool,
        waiting: (VoicePermissionKind?) -> Void
    ) async -> VoicePermissionOutcome {
        for kind in VoicePermissionKind.allCases {
            guard active(), !Task.isCancelled else { return .cancelled }
            var state = source.state(kind)
            if state == .notDetermined {
                guard requestIfNeeded else { return .blocked(.init(kind: kind, state: state)) }
                waiting(kind)
                state = await source.request(kind)
                guard active(), !Task.isCancelled else { return .cancelled }
                waiting(nil)
            }
            guard state == .authorized else { return .blocked(.init(kind: kind, state: state)) }
        }
        // Permissions can change in System Settings while a prompt is pending.
        guard active(), !Task.isCancelled else { return .cancelled }
        for kind in VoicePermissionKind.allCases {
            let state = source.state(kind)
            if state != .authorized { return .blocked(.init(kind: kind, state: state)) }
        }
        return .ready
    }
}
