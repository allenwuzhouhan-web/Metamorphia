import AppKit
import Defaults

/// Per-tab open-notch content height (pre-shadow), shared by the three
/// sizing layers — `ContentView.dynamicNotchSize` (SwiftUI frame cap),
/// `MetamorphiaViewModel.calculateDynamicNotchSize` (animated open target)
/// and `AppDelegate.calculateRequiredNotchSize` (window frame). The layers
/// used to hand-copy these branches and drifted: graphing/equation windows
/// were sized to 560/380pt while the SwiftUI frame clamped content to the
/// base ~200pt, and `open()` force-shrank the window under tall tabs the
/// window path had sized correctly.
///
/// Returns `nil` for tabs with no height override — callers fall through
/// to their own base/stats handling.
@MainActor
enum NotchTabSizing {
    static func height(for view: NotchViews, base: CGFloat, notesPreferred: CGFloat) -> CGFloat? {
        switch view {
        case .timer:
            // Extra space for timer presets.
            return 250
        case .notes, .clipboard:
            return max(base, notesPreferred)
        case .terminal:
            // Up to terminalMaxHeightFraction of the screen, never under 300pt.
            let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
            return max(300, screenHeight * Defaults[.terminalMaxHeightFraction])
        case .graphing:
            // Graphing calculator: canvas + curve list + parameter sliders.
            let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
            return min(screenHeight * 0.6, 560)
        case .equation:
            // LaTeX scratchpad: editor + live preview + export toolbar.
            return max(base, 380)
        case .tools:
            // Scratchpad tools tray: a compact grid of draggable tool tiles.
            return max(base, 200)
        case .commandBar:
            let cmdVM = CommandBarCoordinator.shared.viewModel
            return CommandBarNotchSizing.height(
                preferred: cmdVM?.commandBarPreferredHeight,
                compacted: cmdVM?.isResponseCompacted ?? false
            )
        default:
            return nil
        }
    }
}
