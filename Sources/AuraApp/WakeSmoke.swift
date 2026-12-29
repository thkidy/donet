import AppKit
import AuraVoice
import Foundation
import SwiftUI

/// Only used by Swift tests and --ui-test --ui-wake. Never invokes the real
/// microphone, TCC, speech model or audio APIs.
@MainActor final class WakeMockDriver: WakeDriver {
    struct Callbacks {
        let activated: @MainActor () -> Void
        let ended: @MainActor () -> Void
        let blocked: @MainActor (VoicePermissionIssue) -> Void
        let failed: @MainActor (String) -> Void
    }

    var authorizations: [Bool] = []
    var result: VoicePermissionOutcome = .ready
    var holdAuthorization = false
    var pending: CheckedContinuation<VoicePermissionOutcome, Never>?
    var arms = 0
    var stops = 0
    var active = false
    var language = ""
    var callbacks: Callbacks?
    var lastCallbacks: Callbacks?

    func authorize(requestIfNeeded: Bool, active: () -> Bool,
                   waiting: (VoicePermissionKind?) -> Void) async -> VoicePermissionOutcome {
        authorizations.append(requestIfNeeded)
        if holdAuthorization {
            waiting(.microphone)
            return await withCheckedContinuation { pending = $0 }
        }
        return result
    }
    func arm(language: String, mayStart: @escaping @MainActor () -> Bool,
             started: @escaping @MainActor () -> Void, activated: @escaping @MainActor () -> Void,
             ended: @escaping @MainActor () -> Void, blocked: @escaping @MainActor (VoicePermissionIssue) -> Void,
             failed: @escaping @MainActor (String) -> Void) {
        guard mayStart() else { ended(); return }
        arms += 1
        active = true
        self.language = language
        let bundle = Callbacks(activated: activated, ended: ended, blocked: blocked, failed: failed)
        callbacks = bundle
        lastCallbacks = bundle
        started()
    }
    private func detach() -> Callbacks? {
        guard let callbacks else { return nil }
        self.callbacks = nil
        active = false
        callbacks.ended()
        return callbacks
    }
    func stopWake() {
        if active { stops += 1 }
        _ = detach()
    }
    func simulateWake() { detach()?.activated() }
    func simulateEnd() { _ = detach() }
    func simulateFailure() { detach()?.failed("Тестовая ошибка локальной службы") }
    func simulatePermission(_ issue: VoicePermissionIssue) { detach()?.blocked(issue) }
    func resolve(_ value: VoicePermissionOutcome) {
        let continuation = pending
        pending = nil
        continuation?.resume(returning: value)
    }
}

@MainActor struct WakeToggleTestAnchor: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker { Marker(frame: .zero) }
    func updateNSView(_ nsView: Marker, context: Context) {}

    /// Reveal the actual Voice section in the test window's grouped Form.
    /// The page may create lazy rows only as they scroll into view.
    static func reveal(in window: NSWindow?) {
        guard CommandLine.arguments.contains("--ui-test"), let root = window?.contentView else { return }
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let forms = scrollViews(root).sorted { $0.bounds.width * $0.bounds.height > $1.bounds.width * $1.bounds.height }
        guard let form = forms.first, let document = form.documentView else { return }
        let y = document.isFlipped ? max(document.bounds.minY, document.bounds.maxY - form.contentView.bounds.height) : document.bounds.minY
        form.contentView.scroll(to: NSPoint(x: form.contentView.bounds.minX, y: y))
        form.reflectScrolledClipView(form.contentView)
        window?.displayIfNeeded()
    }

    /// Dispatch mouse events only to the isolated AURA test window. The
    /// transparent marker's position is the actual Settings toggle bounds.
    static func press(in window: NSWindow?) -> Bool {
        guard CommandLine.arguments.contains("--ui-test"), CommandLine.arguments.contains("--ui-wake"),
              let window, let root = window.contentView, window.isVisible else { return false }
        func find(_ view: NSView) -> Marker? {
            if let marker = view as? Marker { return marker }
            for subview in view.subviews { if let found = find(subview) { return found } }
            return nil
        }
        guard let marker = find(root), marker.window === window,
              marker.bounds.width > 35, marker.bounds.height > 12 else { return false }
        _ = marker.scrollToVisible(marker.bounds)
        window.displayIfNeeded()
        let local = NSPoint(x: marker.bounds.maxX - 15, y: marker.bounds.midY)
        let relative = marker.convert(local, to: root)
        guard root.bounds.contains(relative) else { return false }
        let point = marker.convert(local, to: nil)
        let now = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                            timestamp: now, windowNumber: window.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                                          timestamp: now + 0.01, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 1, clickCount: 1, pressure: 0) else { return false }
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        return true
    }
}
