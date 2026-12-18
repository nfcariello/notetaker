import CoreGraphics

/// One display, in global screen coordinates, with its camera notch if it has one.
struct ScreenGeometry: Equatable {
    var frame: CGRect
    /// The horizontal span the notch covers (between the menu bar's left and right areas).
    var notch: ClosedRange<CGFloat>?
}

/// Whether the menu bar icon can actually be seen.
///
/// When the menu bar is full (common on MacBooks with a notch, and during calls,
/// when macOS adds its own microphone and recording indicators) macOS hides the
/// icons that don't fit by parking their windows below the screen. The icon still
/// reports itself as visible, so the only reliable sign is where its window is.
enum MenuBarPlacement {
    static func isShown(itemFrame: CGRect?, screens: [ScreenGeometry]) -> Bool {
        guard let item = itemFrame, item.width > 0, item.height > 0 else { return false }
        for screen in screens {
            // An auto-hiding menu bar slides up off its screen; it returns on hover.
            if item.minY >= screen.frame.maxY, item.midX >= screen.frame.minX, item.midX < screen.frame.maxX {
                return true
            }
            let onScreen = item.intersection(screen.frame)
            guard !onScreen.isNull, onScreen.width * onScreen.height >= item.width * item.height / 2 else { continue }
            guard let notch = screen.notch else { return true }
            let behindNotch = max(0, min(onScreen.maxX, notch.upperBound) - max(onScreen.minX, notch.lowerBound))
            return onScreen.width - behindNotch >= item.width / 2
        }
        return false
    }
}
