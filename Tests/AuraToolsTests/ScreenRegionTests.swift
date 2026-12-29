import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
@testable import AuraTools

struct ScreenRegionTests {
    private let window = CGRect(x: 100, y: 80, width: 700, height: 500)
    private let display = CGRect(x: 0, y: 0, width: 1200, height: 800)
    private var target: ScreenRegionTarget {
        ScreenRegionTarget(windowID: 17, processID: 23, bundleID: "com.apple.TextEdit", title: "Document",
                           frame: window, displayID: 1, displayFrame: display)
    }
    private var approvedWindow: ScreenRegionWindow {
        ScreenRegionWindow(id: 17, pid: 23, layer: 0, alpha: 1,
                           sharing: CGWindowSharingType.readOnly.rawValue, bounds: window)
    }

    @Test func rejectsMixedInvalidOrOversizedGeometry() {
        let valid = CGRect(x: 120, y: 100, width: 200, height: 150)
        #expect(ScreenRegionGeometry.approved(valid, window: window, display: display))
        for bad in [CGRect(x: 99, y: 100, width: 200, height: 150),
                    CGRect(x: 120, y: 100, width: 900, height: 150),
                    CGRect(x: 120, y: 100, width: 7, height: 150),
                    CGRect(x: 120.5, y: 100, width: 200, height: 150),
                    CGRect(x: 200, y: 150, width: -30, height: 20),
                    CGRect(x: 200, y: 150, width: 30, height: -20),
                    .null, .infinite] {
            #expect(!ScreenRegionGeometry.approved(bad, window: window, display: display))
        }
        #expect(!ScreenRegionGeometry.approved(valid, window: window, display: CGRect(x: 0, y: 0, width: 250, height: 240)))
    }

    @Test func rejectsOcclusionByAnyWindowIncludingBlockedPrivateWindow() {
        let region = CGRect(x: 120, y: 100, width: 200, height: 150)
        let privateWindow = ScreenRegionWindow(id: 18, pid: 24, layer: 0, alpha: 1, sharing: 0,
                                               bounds: CGRect(x: 200, y: 140, width: 100, height: 100))
        let offRegion = ScreenRegionWindow(id: 19, pid: 25, layer: 10, alpha: 1, sharing: 0,
                                            bounds: CGRect(x: 550, y: 140, width: 100, height: 100))
        let transparent = ScreenRegionWindow(id: 20, pid: 25, layer: 10, alpha: 0, sharing: 0,
                                               bounds: region)
        #expect(!ScreenRegionWindow.available([privateWindow, approvedWindow], target: target, region: region))
        #expect(ScreenRegionWindow.available([approvedWindow, privateWindow], target: target, region: region))
        #expect(ScreenRegionWindow.available([offRegion, transparent, approvedWindow], target: target, region: region))
    }

    @Test func rejectsBlockedMovedOrReplacedTarget() {
        let region = CGRect(x: 120, y: 100, width: 200, height: 150)
        let blocked = ScreenRegionWindow(id: 17, pid: 23, layer: 0, alpha: 1, sharing: 0, bounds: window)
        let replaced = ScreenRegionWindow(id: 17, pid: 24, layer: 0, alpha: 1, sharing: 1, bounds: window)
        let moved = ScreenRegionWindow(id: 17, pid: 23, layer: 0, alpha: 1, sharing: 1, bounds: window.offsetBy(dx: 1, dy: 0))
        for candidate in [blocked, replaced, moved] {
            #expect(!ScreenRegionWindow.available([candidate], target: target, region: region))
        }
        #expect(!ScreenRegionWindow.available([], target: target, region: region))
    }

    @Test func syntheticRegionOCRAndImageEncoding() async throws {
        let bitmap = try #require(CGContext(data: nil, width: 900, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 900, height: 200))
        let font = CTFontCreateWithName("Helvetica" as CFString, 64, nil)
        let line = NSAttributedString(string: "AURA REGION TEST", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        bitmap.textPosition = CGPoint(x: 48, y: 70)
        CTLineDraw(CTLineCreateWithAttributedString(line), bitmap)
        let image = try #require(bitmap.makeImage())
        let text = try await ScreenRegion.recognize(image)
        #expect(text.localizedCaseInsensitiveContains("REGION"))
        let bytes = try await ScreenRegion.jpeg(image)
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 900 && decoded.height == 200)
    }
}
