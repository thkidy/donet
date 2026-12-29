import AppKit
import SwiftUI
import AuraMemory

/// Geometry probes only exist in an explicitly requested, isolated mock GUI run.
/// They never interact with the real desktop or the system accessibility server.
enum DesignLocation: Equatable {
    case navigation(Page), editor, consent, summary, details, expandedDetails, cancel
    case completedAnswer, cloudSetup
}

private struct DesignMarker: NSViewRepresentable {
    let location: DesignLocation
    final class Marker: NSView {
        var location = DesignLocation.editor
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker {
        let result = Marker()
        result.location = location
        return result
    }
    func updateNSView(_ nsView: Marker, context: Context) { nsView.location = location }
}

extension View {
    func designAnchor(_ location: DesignLocation, when enabled: Bool = true) -> some View {
        background {
            if enabled && DesignSmoke.enabled {
                DesignMarker(location: location).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

@MainActor enum DesignSmoke {
    nonisolated static let enabled: Bool = {
        let args = CommandLine.arguments
        return args.contains("--ui-test") && args.contains("--ui-web-search") && args.contains("--ui-card-snapshot")
            && !args.contains(where: { $0.hasPrefix("--ui-") && $0.contains("live") })
    }()

    static func inspect(_ window: NSWindow?, session: Session) async -> String? {
        guard enabled else { return nil }
        guard let window, let root = window.contentView, window.isVisible,
              let mock = session.webSearchProvider as? WebSearchMockProvider,
              session.history.isEmpty, session.turns.isEmpty, session.request.isEmpty,
              !session.busy, session.approval == nil, !session.privateMode,
              (await mock.queries).isEmpty else { return "design-requires-isolated-empty-fixture" }

        let originalFrame = window.frame, originalAppearance = window.appearance
        let originalConfig = session.config, originalPage = session.page
        let captures = FileManager.default.temporaryDirectory.appending(path: "Donet-design-" + UUID().uuidString, directoryHint: .isDirectory)
        defer {
            if session.approval?.webAutoConsent == true { session.cancel() }
            session.config = originalConfig
            session.page = originalPage
            window.appearance = originalAppearance
            window.setFrame(originalFrame, display: true, animate: false)
        }
        do {
            try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            session.config = try ReasoningSmokeFixture.settings(directory: captures, from: originalConfig)
        } catch { return "design-create-fixture" }

        session.page = .chats
        var failures: [String] = []
        let cases: [(String, NSAppearance.Name, NSSize)] = [
            ("dark", .darkAqua, .init(width: 996, height: 692)),
            ("light-narrow", .aqua, .init(width: 810, height: 580))
        ]
        for (name, appearance, size) in cases {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(size)
            await settle(window)
            let nav = Page.allCases.map { marker(.navigation($0), in: root) }
            if nav.count != Page.allCases.count || nav.contains(where: { !visible($0, root) }) {
                failures.append(name + "-sidebar")
            }
            guard let editor = marker(.editor, in: root), visible(editor, root),
                  WebSearchClickAnchor.fullyVisible(.modes, in: window) else {
                failures.append(name + "-editor"); continue
            }
            do { try capture(window: window, to: captures.appending(path: "empty-" + name + ".png")) }
            catch { failures.append(name + "-empty-snapshot") }

            // No dispatch into a model, provider, microphone, or another app.
            // The production action creates the exact opt-in populated by the
            // mock provider; consent remains OFF throughout this exercise.
            session.askToEnableWebAutoSearch()
            await settle(window)
            guard session.approval?.webAutoConsent == true, !session.webAutoSearchEnabled,
                  let card = marker(.consent, in: root), let summary = marker(.summary, in: root),
                  visible(card, root), visible(summary, root),
                  WebSearchClickAnchor.fullyVisible(.autoConsentConfirm, in: window) else {
                print("Design:auto visibility", name, "approved?", session.approval?.webAutoConsent as Any, "eligible", session.canToggleWebSearch,
                      "root", root.bounds, "consent", marker(.consent, in: root).map { [$0.bounds, $0.visibleRect, $0.convert($0.bounds, to: root)] } as Any,
                      "summary", marker(.summary, in: root).map { [$0.bounds, $0.visibleRect, $0.convert($0.bounds, to: root)] } as Any,
                      "cta", WebSearchClickAnchor.locate(.autoConsentConfirm, in: window).map { [$0.bounds, $0.visibleRect, $0.convert($0.bounds, to: root)] } as Any)
                try? capture(window: window, to: captures.appending(path: "diagnostic-consent-" + name + ".png"))
                failures.append(name + "-auto-visible")
                session.cancel(); continue
            }
            let box = card.convert(card.bounds, to: root), input = editor.convert(editor.bounds, to: root)
            let gap = root.isFlipped ? input.minY - box.maxY : box.minY - input.maxY
            if box.height > min(205, root.bounds.height * 0.4) || box.width > 521 || !(-2...50).contains(gap) {
                failures.append(name + "-consent-not-inline")
            }
            print("Design UI", name, "editor", Int(input.width), "auto card", Int(box.width), "×", Int(box.height),
                  "gap", Int(gap), "sidebar items", nav.compactMap { $0 }.count)
            do { try capture(window: window, to: captures.appending(path: "consent-" + name + ".png")) }
            catch { failures.append(name + "-consent-snapshot") }
            if !press(.details, in: window) { failures.append(name + "-disclosure-click") }
            await settle(window)
            if !visible(marker(.expandedDetails, in: root), root) || session.webAutoSearchEnabled {
                failures.append(name + "-details-state")
            }
            if !press(.cancel, in: window) { failures.append(name + "-cancel-click") }
            await settle(window)
            let sentQueries = await mock.queries
            if session.approval != nil || session.webAutoSearchEnabled || !sentQueries.isEmpty {
                failures.append(name + "-cancel-state")
                session.cancel()
            }

            // In-memory history of a single synthetic turn, never submitted or saved.
            let turn = Turn(thread: session.thread, question: "Покажи пример",
                            answer: "## Проверка интерфейса\n- **Текст** и `код`.\n```swift\nlet answer = 42\n```", model: "Тестовая модель")
            session.turns = [turn]
            await settle(window)
            if !visible(marker(.completedAnswer, in: root), root) { failures.append(name + "-history-answer-visible") }
            else {
                do { try capture(window: window, to: captures.appending(path: "answer-" + name + ".png")) }
                catch { failures.append(name + "-answer-snapshot") }
            }
            session.turns = []
            let mode = session.config.mode
            session.config.mode = .cloud
            session.page = .models
            await settle(window)
            if !visible(marker(.cloudSetup, in: root), root) { failures.append(name + "-cloud-setup-visible") }
            else {
                do { try capture(window: window, to: captures.appending(path: "cloud-" + name + ".png")) }
                catch { failures.append(name + "-cloud-snapshot") }
            }
            session.config.mode = mode
            session.page = .chats
            await settle(window)
        }
        print("Design UI mock captures:", captures.path, failures.isEmpty ? "PASS" : failures.joined(separator: ","))
        return failures.isEmpty ? nil : failures.joined(separator: ",")
    }

    private static func settle(_ window: NSWindow) async {
        try? await Task.sleep(for: .milliseconds(160))
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    private static func marker(_ location: DesignLocation, in view: NSView) -> DesignMarker.Marker? {
        if let match = view as? DesignMarker.Marker, match.location == location, match.window != nil { return match }
        for child in view.subviews {
            if let match = marker(location, in: child) { return match }
        }
        return nil
    }
    private static func visible(_ marker: DesignMarker.Marker?, _ root: NSView) -> Bool {
        guard let marker, marker.window === root.window, marker.bounds.width > 3, marker.bounds.height > 2 else { return false }
        let frame = marker.convert(marker.bounds, to: root)
        return root.bounds.insetBy(dx: -1, dy: -1).contains(frame) && marker.visibleRect.height + 1 >= marker.bounds.height
    }
    private static func press(_ location: DesignLocation, in window: NSWindow) -> Bool {
        guard let root = window.contentView, let view = marker(location, in: root), visible(view, root) else { return false }
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let time = ProcessInfo.processInfo.systemUptime
        for (offset, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: time + Double(offset) / 100,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: offset, clickCount: 1,
                                                 pressure: 1) else { return false }
            NSApp.postEvent(event, atStart: false)
        }
        return true
    }
    private enum CaptureFailure: Error { case unsupported }
    /// Render just our fixture's own NSView tree, without CGWindow / screen
    /// capture privileges. NSView caches may contain transparent window pixels;
    /// resolve them against this test window's semantic macOS background.
    private static func capture(window: NSWindow, to file: URL) throws {
        guard let content = window.contentView else { throw CaptureFailure.unsupported }
        let view = content.superview ?? content
        guard view.window === window, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CaptureFailure.unsupported }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let source = rep.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw CaptureFailure.unsupported }
        let rect = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            ctx.setFillColor(NSColor.windowBackgroundColor.usingColorSpace(.sRGB)?.cgColor ?? CGColor(gray: 0.5, alpha: 1))
            ctx.fill(rect)
        }
        ctx.draw(source, in: rect)
        guard let image = ctx.makeImage(), let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CaptureFailure.unsupported
        }
        try data.write(to: file, options: .atomic)
    }
}
