import Foundation

/// The coverage line that opens a tool result.
///
/// Tools that answer from a window or a capped list used to return the matches
/// and nothing else — a calendar tool asked about August returned its default
/// seven days, and the model relayed that as "that's all I have in August".
/// The window *was* mentioned, in prose, mid-sentence, and the model skimmed
/// past it. Nothing about that is surprising: important facts buried in prose
/// get treated like prose.
///
/// So every bounded result opens with the same line, in the same shape, in the
/// same place. It says what was examined, how much of it came back, and — when
/// the answer is partial — that saying "that's everything" would be wrong. A
/// fixed position and a fixed vocabulary are the point: the model does not have
/// to notice that this result happens to have a caveat, because the line is
/// always there and always says the same kinds of things.
public struct ToolResultScope: Sendable {
    /// What was actually examined — a date window, a search root, a query.
    /// Write it concretely: "2026-08-02 → 2026-08-31 (30 days), all calendars".
    public let searched: String
    /// Total matches that exist within `searched`.
    public let found: Int
    /// How many of them are listed below. Less than `found` means truncated.
    public let shown: Int
    /// What was deliberately left out, when a reader could reasonably assume
    /// otherwise — "events before Aug 2", "calendars you have not granted".
    public let excluded: String?

    public init(searched: String, found: Int, shown: Int, excluded: String? = nil) {
        self.searched = searched
        self.found = found
        self.shown = shown
        self.excluded = excluded
    }

    /// The line itself. Always first, always prefixed `SCOPE —`.
    public func line() -> String {
        var parts = ["SCOPE — searched \(searched)"]

        if found == 0 {
            parts.append("0 matches")
        } else if shown < found {
            parts.append("\(found) match(es), \(shown) shown")
        } else {
            parts.append("\(found) match(es), all shown")
        }

        if let excluded, !excluded.isEmpty {
            parts.append("not searched: \(excluded)")
        }

        var line = parts.joined(separator: " · ") + "."

        if shown < found {
            line += " INCOMPLETE — \(found - shown) more match(es) exist."
                + " Do not say or imply this is everything; widen the search or raise the limit first."
        } else {
            line += " This is the whole of what was searched — anything outside it was not examined,"
                + " so do not describe this as everything unless the user asked about exactly this range."
        }

        return line
    }

    /// The scope line followed by `body`, or by a plain "nothing found" when
    /// there is no body to show.
    public func report(_ body: [String], empty: String = "No matches.") -> String {
        guard !body.isEmpty else { return line() + "\n" + empty }
        return line() + "\n" + body.joined(separator: "\n")
    }
}
