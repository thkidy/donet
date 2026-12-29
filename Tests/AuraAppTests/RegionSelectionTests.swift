import Foundation
import Testing
@testable import AuraApp

struct RegionSelectionTests {
    @Test func selectionRoundsInwardAndCannotEscapeWindow() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let selection = RegionSelectionGeometry.selection(from: CGPoint(x: 50.2, y: 60.9),
                                                          to: CGPoint(x: 10.3, y: 20.4), viewport: bounds)
        #expect(selection == CGRect(x: 11, y: 21, width: 39, height: 39))
        #expect(RegionSelectionGeometry.selection(from: .zero, to: CGPoint(x: 401, y: 100), viewport: bounds) == nil)
        #expect(RegionSelectionGeometry.selection(from: CGPoint(x: -1, y: 0), to: CGPoint(x: 20, y: 20), viewport: bounds) == nil)
        #expect(RegionSelectionGeometry.selection(from: .zero, to: CGPoint(x: 3, y: 100), viewport: bounds) == nil)
    }

    @Test func convertsPrimaryScreenGeometryWithoutGuessingOtherDisplays() {
        let display = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let window = CGRect(x: 100, y: 90, width: 600, height: 400)
        #expect(RegionSelectionGeometry.overlayFrame(window: window, display: display, screen: display) ==
                CGRect(x: 100, y: 310, width: 600, height: 400))
        #expect(RegionSelectionGeometry.overlayFrame(window: window, display: display, screen: CGRect(x: 0, y: 0, width: 1600, height: 800)) == nil)
        #expect(RegionSelectionGeometry.overlayFrame(window: window.offsetBy(dx: 800, dy: 0), display: display, screen: display) == nil)
        #expect(RegionSelectionGeometry.globalRect(CGRect(x: 20, y: 30, width: 80, height: 90), in: window) ==
                CGRect(x: 120, y: 120, width: 80, height: 90))
    }

    @MainActor @Test func localRegionFlagFollowsAttachmentAndPrivateTransition() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "AuraRegionFixture-\(UUID())")
        let domain = "AuraRegionFixture-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let state = Session(directory: folder, defaults: defaults)
        state.image = Data([1, 2, 3])
        state.imageMustStayLocal = true
        state.image = nil
        #expect(!state.imageMustStayLocal)
        state.image = Data([1, 2, 3])
        state.imageMustStayLocal = true
        state.privateMode = true
        #expect(state.image == nil)
        #expect(!state.imageMustStayLocal)
    }
}
