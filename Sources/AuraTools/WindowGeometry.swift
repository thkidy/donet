import AppKit
import CoreGraphics

enum WindowPlacement: Sendable, CaseIterable, Equatable {
    case center, left, right, fill
}

struct WindowDisplay: Sendable, Equatable {
    /// Both rectangles use logical AX points, not backing pixels.
    let bounds: CGRect
    let workArea: CGRect
}

/// Pure arithmetic shared by runtime and tests. NSScreen uses bottom-left
/// coordinates; AX uses top-left relative to the primary display, in points.
enum WindowGeometry {
    static func valid(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite && rect.size.width > 0 && rect.size.height > 0
            && rect.maxX.isFinite && rect.maxY.isFinite
    }

    static func fromAppKit(_ rect: CGRect, primary: CGRect) -> CGRect? {
        guard valid(rect), valid(primary) else { return nil }
        let converted = CGRect(x: rect.minX - primary.minX, y: primary.maxY - rect.maxY,
                               width: rect.width, height: rect.height)
        return valid(converted) ? converted : nil
    }

    static func display(frame: CGRect, visibleFrame: CGRect, primary: CGRect) -> WindowDisplay? {
        guard let bounds = fromAppKit(frame, primary: primary),
              let visible = fromAppKit(visibleFrame, primary: primary) else { return nil }
        let workArea = visible.intersection(bounds)
        return valid(workArea) ? WindowDisplay(bounds: bounds, workArea: workArea) : nil
    }

    @MainActor static func screenSnapshot() -> [WindowDisplay] {
        let screens = NSScreen.screens
        guard let primary = screens.first?.frame else { return [] }
        let result = screens.compactMap { display(frame: $0.frame, visibleFrame: $0.visibleFrame, primary: primary) }
        return result.count == screens.count ? result : []
    }

    /// Determine the current screen by the largest intersection with the
    /// original window. Refuse ambiguous equal splits and wholly off-screen windows.
    static func target(for window: CGRect, on displays: [WindowDisplay], placement: WindowPlacement) -> CGRect? {
        guard valid(window) else { return nil }
        var best: WindowDisplay?
        var bestArea: CGFloat = 0
        var ambiguous = false
        for display in displays {
            guard valid(display.bounds), valid(display.workArea) else { continue }
            let overlap = window.intersection(display.bounds)
            guard valid(overlap) else { continue }
            let area = overlap.width * overlap.height
            guard area.isFinite, area > 0 else { continue }
            if area > bestArea {
                best = display
                bestArea = area
                ambiguous = false
            } else if area == bestArea, best?.bounds != display.bounds {
                ambiguous = true
            }
        }
        guard let best, !ambiguous else { return nil }
        let area = best.workArea.intersection(best.bounds)
        guard valid(area) else { return nil }
        let target: CGRect
        switch placement {
        case .center:
            let width = min(window.width, area.width)
            let height = min(window.height, area.height)
            target = CGRect(x: area.midX - width / 2, y: area.midY - height / 2,
                            width: width, height: height)
        case .left, .right:
            // A shared point-aligned boundary keeps both halves inside workArea,
            // including odd or fractional widths, with no backing-scale conversion.
            let half = floor(area.width / 2)
            guard half > 0, area.width - half > 0 else { return nil }
            if placement == .left {
                target = CGRect(x: area.minX, y: area.minY, width: half, height: area.height)
            } else {
                target = CGRect(x: area.minX + half, y: area.minY, width: area.width - half, height: area.height)
            }
        case .fill:
            target = area
        }
        return valid(target) ? target : nil
    }

    static func shrinkFirst(from original: CGSize, to target: CGSize) -> CGSize {
        CGSize(width: min(original.width, target.width), height: min(original.height, target.height))
    }

    static func samePosition(_ lhs: CGPoint, _ rhs: CGPoint, tolerance: CGFloat = 2) -> Bool {
        abs(lhs.x - rhs.x) <= tolerance && abs(lhs.y - rhs.y) <= tolerance
    }

    static func sameSize(_ lhs: CGSize, _ rhs: CGSize, tolerance: CGFloat = 2) -> Bool {
        abs(lhs.width - rhs.width) <= tolerance && abs(lhs.height - rhs.height) <= tolerance
    }
}
