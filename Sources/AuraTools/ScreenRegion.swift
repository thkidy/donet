import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A snapshot of a single approved window, containing geometry and identity but
/// no screen pixels. Only an explicit region-selection UI should request one.
public struct ScreenRegionTarget: Sendable, Equatable {
    public let windowID: CGWindowID
    public let processID: Int32
    public let bundleID: String
    public let title: String
    public let frame: CGRect
    public let displayID: CGDirectDisplayID
    public let displayFrame: CGRect
}

/// Selection math uses Quartz/display points with a top-left origin.
/// Rectangles must lie wholly inside one visible document window and display.
enum ScreenRegionGeometry {
    static func valid(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite && rect.minX.isFinite && rect.minY.isFinite &&
            rect.size.width.isFinite && rect.size.height.isFinite && rect.size.width > 0 && rect.size.height > 0
    }

    static func inside(_ rect: CGRect, _ container: CGRect) -> Bool {
        valid(rect) && valid(container) &&
            rect.minX >= container.minX && rect.minY >= container.minY &&
            rect.maxX <= container.maxX && rect.maxY <= container.maxY
    }

    static func approved(_ region: CGRect, window: CGRect, display: CGRect) -> Bool {
        region.width >= 8 && region.height >= 8 &&
            region.minX.rounded() == region.minX && region.minY.rounded() == region.minY &&
            region.maxX.rounded() == region.maxX && region.maxY.rounded() == region.maxY &&
            inside(region, window) && inside(region, display)
    }

    /// True if any nontransparent window above the target touches the selected
    /// area. A mix of applications is intentionally not a valid capture.
    static func isOccluded(_ rect: CGRect, by windows: [ScreenRegionWindow]) -> Bool {
        windows.contains { $0.alpha > 0 && $0.bounds.intersection(rect).areaIsPositive }
    }
}

private extension CGRect {
    var areaIsPositive: Bool { !isNull && !isInfinite && width > 0 && height > 0 }
}

struct ScreenRegionWindow: Equatable {
    let id: CGWindowID
    let pid: Int32
    let layer: Int
    let alpha: Double
    let sharing: UInt32
    let bounds: CGRect

    /// The order of this list is guaranteed front-to-back by CoreGraphics.
    static func available(_ windows: [Self], target: ScreenRegionTarget, region: CGRect) -> Bool {
        guard let index = windows.firstIndex(where: { $0.id == target.windowID }) else { return false }
        let window = windows[index]
        guard window.pid == target.processID, window.layer == 0, window.alpha == 1,
              window.sharing == CGWindowSharingType.readOnly.rawValue ||
                    window.sharing == CGWindowSharingType.readWrite.rawValue,
              window.bounds == target.frame,
              ScreenRegionGeometry.approved(region, window: target.frame, display: target.displayFrame) else { return false }
        return !ScreenRegionGeometry.isOccluded(region, by: Array(windows.prefix(index)))
    }
}

public enum ScreenRegion {
    private static let changed = "Окно изменилось, скрыто или закрыто другим окном. Вновь откройте нужный документ и повторите выбор области."

    /// Metadata only. Requests Screen Recording permission solely after the
    /// user's explicit region capture action; never samples the desktop.
    @MainActor public static func target(pid: Int32, bundleID: String) async throws -> ScreenRegionTarget {
        guard ContextTools.permitted(bundleID: bundleID, title: "Document") else {
            throw ToolError("Выбор области доступен только в разрешённых документных приложениях. Браузеры и приватные окна исключены.")
        }
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw ToolPermissionIssue.screenRecording
        }
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.owningApplication?.bundleIdentifier == bundleID &&
                $0.windowLayer == 0 && $0.isOnScreen
        }
        guard windows.count == 1, let window = windows.first, let title = window.title,
              ContextTools.permitted(bundleID: bundleID, title: title) else {
            throw ToolError("Оставьте у разрешённого приложения одно видимое окно с открытым документом без личных данных.")
        }
        // Restrict to the primary display. Its logical coordinate origin is
        // zero, avoiding ambiguous multi-display/Retina frame translations.
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
              display.frame.origin == .zero, display.frame == CGDisplayBounds(display.displayID),
              ScreenRegionGeometry.inside(window.frame, display.frame) else {
            throw ToolError("Окно должно целиком находиться на основном дисплее. Захват между экранами не поддерживается.")
        }
        try Task.checkCancellation()
        return ScreenRegionTarget(windowID: window.windowID, processID: pid, bundleID: bundleID, title: title,
                                  frame: window.frame, displayID: display.displayID, displayFrame: display.frame)
    }

    private static func currentWindows() throws -> [ScreenRegionWindow] {
        guard let dictionaries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { throw ToolError(changed) }
        return try dictionaries.map { item in
            guard let id = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue,
                  alpha.isFinite, 0...1 ~= alpha,
                  let sharing = (item[kCGWindowSharingState as String] as? NSNumber)?.uint32Value,
                  let dictionary = item[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  !bounds.isNull, !bounds.isInfinite,
                  bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite, bounds.height.isFinite,
                  bounds.size.width >= 0, bounds.size.height >= 0 else { throw ToolError(changed) }
            return ScreenRegionWindow(id: id, pid: pid, layer: layer, alpha: alpha, sharing: sharing, bounds: bounds)
        }
    }

    @MainActor private static func verified(_ target: ScreenRegionTarget, rect: CGRect) async throws -> (SCDisplay, SCWindow) {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw ToolPermissionIssue.screenRecording }
        guard CGMainDisplayID() == target.displayID,
              CGDisplayBounds(target.displayID) == target.displayFrame,
              ScreenRegionGeometry.approved(rect, window: target.frame, display: target.displayFrame) else {
            throw ToolError(changed)
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter {
            $0.owningApplication?.processID == target.processID &&
                $0.owningApplication?.bundleIdentifier == target.bundleID && $0.windowLayer == 0 && $0.isOnScreen
        }
        guard windows.count == 1, let window = windows.first, window.windowID == target.windowID,
              window.title == target.title, ContextTools.permitted(bundleID: target.bundleID, title: target.title),
              window.frame == target.frame,
              let display = content.displays.first(where: { $0.displayID == target.displayID }),
              display.frame == target.displayFrame,
              ScreenRegionWindow.available(try currentWindows(), target: target, region: rect) else {
            throw ToolError(changed)
        }
        try Task.checkCancellation()
        return (display, window)
    }

    /// Called only after the user confirms the drag-selected rectangle. The
    /// display-style filter explicitly includes one window and samples the
    /// region directly. Single-window filters ignore sourceRect on macOS, so
    /// capturing an entire desktop-independent window and cropping it is not used.
    @MainActor public static func capture(_ target: ScreenRegionTarget, rect: CGRect) async throws -> CGImage {
        let (display, window) = try await verified(target, rect: rect)
        let filter = SCContentFilter(display: display, including: [window])
        filter.includeMenuBar = false
        let config = SCScreenshotConfiguration()
        config.sourceRect = rect  // primary display only, zero logical origin
        let scale = min(2, 1600 / max(rect.width, rect.height))
        config.width = max(1, Int((rect.width * scale).rounded(.down)))
        config.height = max(1, Int((rect.height * scale).rounded(.down)))
        config.showsCursor = false
        config.ignoreShadows = true
        config.ignoreClipping = false
        config.includeChildWindows = false
        config.dynamicRange = .sdr
        config.fileURL = nil
        try Task.checkCancellation()
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        // Do not release an unexpected-size or file-backed image. Also reject
        // geometry, title, visibility, sharing or stacking-order changes.
        guard output.fileURL == nil, let image = output.sdrImage,
              image.width == config.width, image.height == config.height else {
            throw ToolError("Размер снимка не соответствует выбранной области. Изображение не обработано.")
        }
        _ = try await verified(target, rect: rect)
        return image
    }

    @concurrent public static func recognize(_ image: CGImage) async throws -> String {
        try ContextTools.recognize(image)
    }

    /// Encodes an in-memory, metadata-free image only. No intermediate file.
    @concurrent public static func jpeg(_ image: CGImage) async throws -> Data {
        try Task.checkCancellation()
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ToolError("Не удалось обработать выбранную область.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(destination), bytes.length > 0, bytes.length <= 8 * 1024 * 1024 else {
            throw ToolError("Не удалось обработать выбранную область.")
        }
        try Task.checkCancellation()
        return bytes as Data
    }
}
