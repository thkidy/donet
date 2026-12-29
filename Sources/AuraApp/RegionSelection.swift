import AppKit
import AuraTools

/// Select only whole display points inside the overlay; never expand or clamp
/// a drag outside the allowed window into a different capture.
enum RegionSelectionGeometry {
    static func selection(from a: CGPoint, to b: CGPoint, viewport: CGRect) -> CGRect? {
        guard [a.x, a.y, b.x, b.y, viewport.width, viewport.height].allSatisfy(\.isFinite),
              viewport.origin == .zero, viewport.width > 0, viewport.height > 0,
              min(a.x, b.x) >= 0, min(a.y, b.y) >= 0,
              max(a.x, b.x) <= viewport.width, max(a.y, b.y) <= viewport.height else { return nil }
        // Round inward, so the capture never extends beyond the drag.
        let x = ceil(min(a.x, b.x)), y = ceil(min(a.y, b.y))
        let width = floor(max(a.x, b.x)) - x, height = floor(max(a.y, b.y)) - y
        guard width >= 8, height >= 8 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func overlayFrame(window: CGRect, display: CGRect, screen: CGRect) -> CGRect? {
        guard display.origin == .zero, display.size == screen.size, display.contains(window),
              !window.isEmpty, !window.isNull, !window.isInfinite else { return nil }
        return CGRect(x: screen.minX + window.minX,
                      y: screen.maxY - window.maxY, width: window.width, height: window.height)
    }

    static func globalRect(_ selection: CGRect, in window: CGRect) -> CGRect? {
        // Normalize against global integral points, even if the underlying
        // window happened to have a fractional point origin.
        let x = ceil(window.minX + selection.minX), y = ceil(window.minY + selection.minY)
        let width = floor(window.minX + selection.maxX) - x, height = floor(window.minY + selection.maxY) - y
        guard width >= 8, height >= 8, width.isFinite, height.isFinite else { return nil }
        let result = CGRect(x: x, y: y, width: width, height: height)
        return window.contains(result) ? result : nil
    }
}

private final class RegionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor private final class RegionCanvas: NSView {
    private var start: CGPoint?
    private var selection: CGRect?
    private var dragging = false
    var finish: ((CGRect?) -> Void)?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        selection = nil
        dragging = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let start else { return }
        selection = RegionSelectionGeometry.selection(from: start, to: convert(event.locationInWindow, from: nil), viewport: bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        if let start {
            selection = RegionSelectionGeometry.selection(from: start, to: convert(event.locationInWindow, from: nil), viewport: bounds)
        }
        dragging = false
        self.start = nil
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: finish?(nil) // Escape
        case 36, 76: // Return / keypad Enter
            guard !dragging, let selection else { return }
            finish?(selection)
        default: super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) { finish?(nil) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor.black.withAlphaComponent(0.24).cgColor)
        context.fill(bounds)
        if let selection {
            context.clear(selection)
            context.setStrokeColor(NSColor.systemTeal.cgColor)
            context.setLineWidth(2)
            context.stroke(selection.insetBy(dx: 1, dy: 1))
        }
        let message = selection == nil
            ? "Перетащите курсор внутри окна · Esc — отменить"
            : "Return — захватить выбранное · Esc — отменить"
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                         .foregroundColor: NSColor.white]
        let size = (message as NSString).size(withAttributes: attributes)
        let bubble = CGRect(x: max(4, (bounds.width - size.width - 20) / 2), y: 8,
                            width: min(bounds.width - 8, size.width + 20), height: size.height + 14)
        if bubble.width > 0 {
            NSColor.black.withAlphaComponent(0.83).setFill()
            NSBezierPath(roundedRect: bubble, xRadius: 8, yRadius: 8).fill()
            (message as NSString).draw(in: bubble.insetBy(dx: 10, dy: 7), withAttributes: attributes)
        }
    }
}

/// A transparent selection surface over one previously verified document
/// window. It never reads or previews the underlying pixels.
@MainActor final class RegionPicker: NSObject, NSWindowDelegate {
    private var panel: RegionOverlayPanel?
    private var continuation: CheckedContinuation<CGRect?, Never>?
    private var timeout: Task<Void, Never>?

    func select(_ target: ScreenRegionTarget) async throws -> CGRect? {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == target.displayID
        }), let frame = RegionSelectionGeometry.overlayFrame(window: target.frame, display: target.displayFrame, screen: screen.frame) else {
            throw RegionSelectionError.unavailable
        }
        try Task.checkCancellation()
        let selection: CGRect? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGRect?, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                self.continuation = continuation
                let panel = RegionOverlayPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
                panel.setFrame(frame, display: true)
                panel.level = .floating
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hasShadow = false
                panel.sharingType = .none
                panel.isReleasedWhenClosed = false
                panel.hidesOnDeactivate = true
                panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
                panel.delegate = self
                let canvas = RegionCanvas(frame: CGRect(origin: .zero, size: frame.size))
                canvas.finish = { [weak self] in self?.finish($0) }
                canvas.autoresizingMask = [.width, .height]
                panel.contentView = canvas
                self.panel = panel
                panel.makeKeyAndOrderFront(nil)
                panel.makeFirstResponder(canvas)
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(40)) } catch { return }
                    self?.finish(nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(nil) }
        }
        try Task.checkCancellation()
        guard let selection else { return nil }
        guard let region = RegionSelectionGeometry.globalRect(selection, in: target.frame) else {
            throw RegionSelectionError.unavailable
        }
        return region
    }

    private func finish(_ selection: CGRect?) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
        continuation.resume(returning: selection)
    }

    func windowDidResignKey(_ notification: Notification) { finish(nil) }
    func windowWillClose(_ notification: Notification) { finish(nil) }
}

private enum RegionSelectionError: LocalizedError {
    case unavailable
    var errorDescription: String? { "Не удалось безопасно сопоставить область с основным дисплеем." }
}
