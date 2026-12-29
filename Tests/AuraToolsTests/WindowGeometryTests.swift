import CoreGraphics
import Testing
@testable import AuraTools

@Suite("Safe window layout")
struct WindowGeometryTests {
    private let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func logicalPointConversionOnAllScreenSides() throws {
        let main = try #require(WindowGeometry.display(
            frame: primary, visibleFrame: CGRect(x: 0, y: 50, width: 1440, height: 820), primary: primary))
        #expect(main.bounds == CGRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(main.workArea == CGRect(x: 0, y: 30, width: 1440, height: 820))

        // A mixed-DPI external display is represented in logical points,
        // regardless of either screen's physical backing size.
        let left = try #require(WindowGeometry.display(
            frame: CGRect(x: -1920, y: -200, width: 1920, height: 1080),
            visibleFrame: CGRect(x: -1880, y: -160, width: 1880, height: 980), primary: primary))
        #expect(left.bounds == CGRect(x: -1920, y: 20, width: 1920, height: 1080))
        #expect(left.workArea == CGRect(x: -1880, y: 80, width: 1880, height: 980))

        let above = try #require(WindowGeometry.display(
            frame: CGRect(x: 0, y: 900, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 920, width: 1920, height: 1020), primary: primary))
        #expect(above.bounds == CGRect(x: 0, y: -1080, width: 1920, height: 1080))
        #expect(above.workArea == CGRect(x: 0, y: -1040, width: 1920, height: 1020))

        let below = try #require(WindowGeometry.display(
            frame: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: -1060, width: 1920, height: 1040), primary: primary))
        #expect(below.bounds == CGRect(x: 0, y: 900, width: 1920, height: 1080))
        #expect(below.workArea == CGRect(x: 0, y: 920, width: 1920, height: 1040))
    }

    @Test func choosesWindowScreenRatherThanActivePanel() throws {
        let main = try #require(WindowGeometry.display(
            frame: primary, visibleFrame: CGRect(x: 0, y: 50, width: 1440, height: 820), primary: primary))
        let right = try #require(WindowGeometry.display(
            frame: CGRect(x: 1440, y: 0, width: 1280, height: 720),
            visibleFrame: CGRect(x: 1440, y: 40, width: 1280, height: 680), primary: primary))
        let crossing = CGRect(x: 1300, y: 300, width: 500, height: 300)
        #expect(WindowGeometry.target(for: crossing, on: [main, right], placement: .left)
                == CGRect(x: 1440, y: 180, width: 640, height: 680))
        #expect(WindowGeometry.target(for: crossing, on: [main, right], placement: .right)
                == CGRect(x: 2080, y: 180, width: 640, height: 680))
        #expect(WindowGeometry.target(for: crossing, on: [main, right], placement: .fill) == right.workArea)

        // Distinct equally covered displays cannot be selected unambiguously.
        let exactlyBetween = CGRect(x: 1340, y: 300, width: 200, height: 200)
        #expect(WindowGeometry.target(for: exactlyBetween, on: [main, right], placement: .fill) == nil)
        // An identical mirrored display is not a distinct work area.
        #expect(WindowGeometry.target(for: exactlyBetween, on: [main, main], placement: .fill) == main.workArea)
    }

    @Test func centersWithoutGrowingAndClampsOversizedWindows() throws {
        let display = WindowDisplay(bounds: primary, workArea: CGRect(x: 50, y: 30, width: 1390, height: 850))
        let small = CGRect(x: 100, y: 100, width: 500, height: 400)
        #expect(WindowGeometry.target(for: small, on: [display], placement: .center)
                == CGRect(x: 495, y: 255, width: 500, height: 400))
        let oversized = CGRect(x: -50, y: -30, width: 2100, height: 1400)
        #expect(WindowGeometry.target(for: oversized, on: [display], placement: .center) == display.workArea)
        #expect(WindowGeometry.shrinkFirst(from: CGSize(width: 1000, height: 500), to: CGSize(width: 600, height: 800))
                == CGSize(width: 600, height: 500))
    }

    @Test func halvesStayInsideFractionalVisibleFrame() throws {
        let area = CGRect(x: -20.25, y: 30.5, width: 1001.5, height: 700.5)
        let screen = WindowDisplay(bounds: CGRect(x: -40, y: 0, width: 1100, height: 800), workArea: area)
        let window = CGRect(x: 200, y: 100, width: 400, height: 200)
        let left = try #require(WindowGeometry.target(for: window, on: [screen], placement: .left))
        let right = try #require(WindowGeometry.target(for: window, on: [screen], placement: .right))
        #expect(left.maxX == right.minX)
        #expect(left.union(right) == area)
        #expect(left.width == 500)
        #expect(right.width == 501.5)
    }

    @Test func rejectsInvalidAndOffscreenGeometry() {
        let screen = WindowDisplay(bounds: primary, workArea: CGRect(x: 0, y: 30, width: 1440, height: 850))
        for invalid in [CGRect.zero, CGRect.null, CGRect.infinite, CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100),
                        CGRect(x: 1, y: 2, width: -100, height: 100), CGRect(x: 5000, y: 5000, width: 400, height: 400)] {
            #expect(WindowGeometry.target(for: invalid, on: [screen], placement: .center) == nil)
        }
        #expect(WindowGeometry.target(for: CGRect(x: 1, y: 2, width: 100, height: 100), on: [], placement: .fill) == nil)
        #expect(WindowGeometry.display(frame: primary, visibleFrame: CGRect(x: 3000, y: 0, width: 200, height: 100), primary: primary) == nil)
    }

    @Test func geometryRequiresExplicitConsentAndEligibleTarget() async throws {
        for text in ["окно по центру", "окно слева", "window right", "maximize window"] {
            let request = try #require(ToolKit.parse(text))
            #expect(request.info.needsTarget)
            #expect(request.info.schema.isEmpty)
            guard case .deny = ToolKit.policy(request, level: .safe, folder: nil, localOnly: true) else {
                Issue.record("Geometry allowed without scoped access: \(text)"); continue
            }
            guard case .confirm = ToolKit.policy(request, level: .scoped, folder: nil, localOnly: true) else {
                Issue.record("Geometry lacks confirmation: \(text)"); continue
            }
            await #expect(throws: ToolError.self) {
                try await ToolKit.run(request, level: .scoped, folder: nil, localOnly: true, confirmed: false)
            }
            // No target is a predictable failure even if confirmation is passed.
            // This test cannot read or mutate a real window or trigger AX TCC.
            await #expect(throws: ToolError.self) {
                try await ToolKit.run(request, level: .scoped, folder: nil, localOnly: true, confirmed: true)
            }
        }
        for bundle in ["com.apple.Safari", "com.1password.1password", "com.other.app"] {
            await #expect(throws: ToolError.self) {
                try await ContextTools.run(.windowCenter, pid: 0, bundleID: bundle)
            }
        }
        #expect(!ContextTools.permitted(bundleID: "com.apple.TextEdit", title: "Passwords"))
        #expect(ToolKit.parse("center window on another screen") == nil)
    }
}
