import CoreGraphics
import Testing

/// Frames measured on a 14" MacBook Pro (1728×1117 points, notch from x 771 to 956)
/// with the menu bar crowded by 30 extra items: shown items stay right of the notch,
/// and macOS parks the ones that don't fit at (0, -33), below the screen.
@Suite struct MenuBarPlacementTests {
    let laptop = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), notch: 771...956)

    @Test func shownRightOfTheNotch() {
        #expect(MenuBarPlacement.isShown(itemFrame: CGRect(x: 967, y: 1084, width: 56, height: 33), screens: [laptop]))
    }

    @Test func hiddenWhenParkedBelowTheScreen() {
        #expect(!MenuBarPlacement.isShown(itemFrame: CGRect(x: 0, y: -33, width: 53, height: 33), screens: [laptop]))
    }

    @Test func hiddenWithoutAWindow() {
        #expect(!MenuBarPlacement.isShown(itemFrame: nil, screens: [laptop]))
    }

    @Test func hiddenWhenMostlyBehindTheNotch() {
        #expect(!MenuBarPlacement.isShown(itemFrame: CGRect(x: 900, y: 1084, width: 60, height: 33), screens: [laptop]))
    }

    @Test func shownWhenOnlyAnEdgeTouchesTheNotch() {
        #expect(MenuBarPlacement.isShown(itemFrame: CGRect(x: 944, y: 1084, width: 79, height: 33), screens: [laptop]))
    }

    @Test func shownOnASecondScreenWithoutANotch() {
        let external = ScreenGeometry(frame: CGRect(x: 1728, y: 0, width: 2560, height: 1440), notch: nil)
        #expect(MenuBarPlacement.isShown(itemFrame: CGRect(x: 3900, y: 1407, width: 40, height: 33),
                                         screens: [laptop, external]))
    }

    /// An auto-hiding menu bar (and the one in a full-screen call) slides above the
    /// screen: that's not "full", and it comes back when the pointer reaches the top.
    @Test func shownWhenTheMenuBarSlidesAboveTheScreen() {
        #expect(MenuBarPlacement.isShown(itemFrame: CGRect(x: 967, y: 1117, width: 56, height: 33), screens: [laptop]))
    }

    @Test func hiddenWhenThereAreNoScreens() {
        #expect(!MenuBarPlacement.isShown(itemFrame: CGRect(x: 967, y: 1084, width: 56, height: 33), screens: []))
    }
}
