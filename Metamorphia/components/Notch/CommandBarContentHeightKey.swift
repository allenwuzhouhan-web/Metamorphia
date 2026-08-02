import AppKit
import SwiftUI

/// Propagates the measured intrinsic height of the command bar's content up
/// to its parent so the notch window can resize to fit. Chosen over a
/// `GeometryReader`-driven `.frame` because reading geometry at the root
/// introduces implicit infinite frames that defeat `.fixedSize`; chosen over
/// `.onGeometryChange` because it's macOS 14+ only.
struct CommandBarContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Single source of truth for the command-bar notch height. Three layers
/// consume it — the SwiftUI frame cap (`ContentView.dynamicNotchSize`), the
/// animated open-notch target (`MetamorphiaViewModel.calculateDynamicNotchSize`)
/// and the window size (`AppDelegate.calculateRequiredNotchSize`). Each used
/// to carry its own hand-copied variant of this formula; the copies drifted
/// (a hardcoded 110pt cap against a `measured + 60` window) and the window
/// ended up taller than the SwiftUI frame, clipping the bar's bottom curve
/// on first open.
enum CommandBarNotchSizing {
    /// Height floor — hugs the idle single-line input row.
    static let minimum: CGFloat = 110
    /// Fixed height while the user has scrolled the response out of the way.
    static let compactedHeight: CGFloat = 118
    /// Chrome the content preference key does not measure: tab header
    /// (~24pt when open) + mainLayout outer bottom padding (12pt) + shadow
    /// inset (18pt) + safety margin. Without it the response bubble's bottom
    /// rounded corner gets eaten by the notch's bottom curve.
    static let chrome: CGFloat = 60
    /// Fallback before the command bar has reported its first measurement.
    static let defaultPreferred: CGFloat = 82

    static func height(preferred: CGFloat?, compacted: Bool) -> CGFloat {
        if compacted { return compactedHeight }
        // Cap at HALF the visible screen so a long response can't take over
        // the desktop — anything taller is a wall of text the user has to
        // scroll anyway, so bound the notch and let the transcript scroll.
        let visible = NSScreen.main?.visibleFrame.height ?? 900
        let screenCap = max(160, (visible - 20) / 2)
        return max(minimum, min(screenCap, (preferred ?? defaultPreferred) + chrome))
    }
}
