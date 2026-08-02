import SwiftUI

/// Pure functions mapping `InputBarState` to view concerns. Kept free of
/// SwiftUI state so both `NotchCommandBarView` and future surfaces can call
/// them without duplicating switch statements.
enum CommandBarStateHelpers {

    /// Human-readable status label shown in the pill when the user is not
    /// actively editing. Empty string = "show placeholder / the TextField".
    ///
    /// T2: `.result` and `.error` return "" because those states now render
    /// the full message in a dedicated bubble below the pill (see
    /// `ResultBubbleView` / `ErrorBubbleView`). The pill itself flips back
    /// to the editable TextField so the user can immediately type the next
    /// question.
    static func statusText(for state: InputBarState) -> String {
        switch state {
        case .ready:
            return ""
        case .processing:
            return "Thinking…"
        case .planning(let summary):
            return summary.isEmpty ? "Planning…" : summary
        case .executing(let name, let step, let total):
            if total > 0 {
                return "Running \(name)… (\(step)/\(total))"
            }
            return "Running \(name)…"
        case .streaming:
            // The full response streams into the transcript bubble right
            // below; echoing a truncated tail here doubled the same text.
            return "Responding…"
        case .voiceListening(let partial):
            return partial.isEmpty ? "Listening…" : partial
        case .result:                   return ""
        case .error:                    return ""
        case .researchChoice:           return "What kind of research?"
        case .browserChoice:            return "Watch or run in background?"
        case .purposeQuestion:          return "What's this document for?"
        case .thoughtRecall(let s):     return s.isEmpty ? "Welcome back" : s
        case .newsBriefing:             return "Morning briefing"
        case .coworkingSuggestion(let t): return t
        case .healthCard(let m):        return m
        }
    }
}
