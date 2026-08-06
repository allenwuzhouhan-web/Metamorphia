//
// Metamorphia — Metamorphia Tool Bindings
//
// Exposes Metamorphia's native managers (TimerManager, ClipboardManager, NotesStore,
// ShelfStateViewModel, ColorPickerManager, CalendarManager, StatsManager) as
// `ToolDefinition`s the AI agent can invoke. This is the "Agent-drives-Metamorphia"
// integration layer — when the user says "start a 5 minute timer", the AI
// actually calls TimerManager.shared.startTimer(...) instead of telling the
// user how to do it manually.
//

import Foundation
import AppKit
import Defaults
import MetamorphiaAgentKit

// MARK: - Timer Tools

public struct StartTimerTool: ToolDefinition {
    public let name = "start_timer"
    public let description = "Start a timer for a specified duration with an optional label. Use when the user says things like 'remind me in 5 minutes' or 'set a 10 minute timer for the pasta'."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "duration_seconds": JSONSchema.integer(description: "Duration in seconds", minimum: 1),
            "label": JSONSchema.string(description: "Optional label shown in the notch"),
        ], required: ["duration_seconds"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let duration: TimeInterval = try {
            if let d = args["duration_seconds"] as? Int { return TimeInterval(d) }
            if let d = args["duration_seconds"] as? Double { return d }
            throw MetamorphiaError.invalidArguments("duration_seconds required")
        }()
        let label = optionalString("label", from: args) ?? "Timer"

        await MainActor.run {
            TimerManager.shared.startTimer(duration: duration, name: label, preset: nil)
        }
        return "Started timer for \(Int(duration))s — \(label)"
    }
}

public struct ListActiveTimersTool: ToolDefinition {
    public let name = "list_timers"
    public let description = "Check whether a timer is currently active and how much time is left."
    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let snapshot: (active: Bool, remaining: TimeInterval, elapsed: TimeInterval) = await MainActor.run {
            let mgr = TimerManager.shared
            return (mgr.isTimerActive, mgr.remainingTime, mgr.elapsedTime)
        }
        guard snapshot.active else { return "No active timer." }
        let mins = Int(snapshot.remaining) / 60
        let secs = Int(snapshot.remaining) % 60
        return "Active timer: \(mins)m \(secs)s remaining (\(Int(snapshot.elapsed))s elapsed)."
    }
}

public struct CancelTimerTool: ToolDefinition {
    public let name = "cancel_timer"
    public let description = "Cancel the currently-running timer."
    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        await MainActor.run {
            TimerManager.shared.stopTimer()
        }
        return "Timer cancelled."
    }
}

// MARK: - Clipboard Tools

public struct ReadClipboardHistoryTool: ToolDefinition {
    public let name = "read_clipboard_history"
    public let description = "Read recent clipboard entries the user copied. Returns most recent first."
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "count": JSONSchema.integer(description: "Number of recent items to return", minimum: 1, maximum: 50),
        ])
    }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let count = max(1, min(50, optionalInt("count", from: args) ?? 10))

        let items: [String] = await MainActor.run {
            ClipboardManager.shared.clipboardHistory.prefix(count).map { item in
                String(describing: item).prefix(120).description
            }
        }
        guard !items.isEmpty else { return "Clipboard history is empty." }
        return items.enumerated().map { idx, txt in "\(idx + 1). \(txt)" }.joined(separator: "\n")
    }
}

public struct SearchClipboardHistoryTool: ToolDefinition {
    public let name = "search_clipboard_history"
    public let description = "Search the clipboard history for entries containing a query string."
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "query": JSONSchema.string(description: "Substring to match (case-insensitive)"),
        ], required: ["query"])
    }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let query = try requiredString("query", from: args).lowercased()

        let matches: [String] = await MainActor.run {
            ClipboardManager.shared.clipboardHistory
                .compactMap { item -> String? in
                    let s = String(describing: item)
                    return s.lowercased().contains(query) ? String(s.prefix(200)) : nil
                }
                .prefix(10)
                .map { $0 }
        }
        guard !matches.isEmpty else { return "No clipboard entries matching '\(query)'." }
        return matches.enumerated().map { idx, txt in "\(idx + 1). \(txt)" }.joined(separator: "\n")
    }
}

// MARK: - Notes Tools (Defaults-backed)

public struct AppendNoteTool: ToolDefinition {
    public let name = "append_note"
    public let description = "Append a new note to the user's saved notes. Use to capture important information the user wants to remember."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "title": JSONSchema.string(description: "Optional title"),
            "body": JSONSchema.string(description: "The note content"),
        ], required: ["body"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let title = optionalString("title", from: args)
        let body = try requiredString("body", from: args)

        await MainActor.run {
            var current = Defaults[.savedNotes]
            let note = NoteItem(
                id: UUID(),
                title: title ?? String(body.prefix(40)),
                content: body,
                creationDate: Date(),
                colorIndex: 0,
                isPinned: false,
                imageFileName: nil
            )
            current.append(note)
            Defaults[.savedNotes] = current
        }
        return "Saved note\(title.map { " '\($0)'" } ?? "")."
    }
}

public struct ReadRecentNotesTool: ToolDefinition {
    public let name = "read_recent_notes"
    public let description = "Return the user's most recent saved notes."
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "limit": JSONSchema.integer(description: "Max notes to return", minimum: 1, maximum: 50),
        ])
    }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let limit = max(1, min(50, optionalInt("limit", from: args) ?? 10))

        let formatted: String = await MainActor.run {
            let notes = Defaults[.savedNotes]
                .sorted { $0.creationDate > $1.creationDate }
                .prefix(limit)
            guard !notes.isEmpty else { return "No notes saved yet." }
            return notes.enumerated().map { idx, note in
                "\(idx + 1). [\(note.title)] \(String(note.content.prefix(160)))"
            }.joined(separator: "\n")
        }
        return formatted
    }
}

// MARK: - Shelf Tools

public struct AddToShelfTool: ToolDefinition {
    public let name = "add_to_shelf"
    public let description = "Drop a file into the Metamorphia Shelf so the user can drag it out later."
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "path": JSONSchema.string(description: "Absolute or ~/-relative path to the file"),
        ], required: ["path"])
    }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let rawPath = try requiredString("path", from: args)
        let expanded = (rawPath as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)

        guard FileManager.default.fileExists(atPath: url.path) else {
            return "Error: file not found at \(url.path)"
        }

        // Build a security-scoped bookmark so the shelf can resolve the path later.
        let bookmark = try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        await MainActor.run {
            let item = ShelfItem(kind: .file(bookmark: bookmark))
            ShelfStateViewModel.shared.add([item])
        }
        return "Added \(url.lastPathComponent) to Shelf."
    }
}

public struct ListShelfTool: ToolDefinition {
    public let name = "list_shelf"
    public let description = "List items currently in the Metamorphia Shelf."
    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let names: [String] = await MainActor.run {
            ShelfStateViewModel.shared.items.map(\.displayName)
        }
        guard !names.isEmpty else { return "Shelf is empty." }
        return names.enumerated().map { idx, name in "\(idx + 1). \(name)" }.joined(separator: "\n")
    }
}

// MARK: - Color Picker

public struct PickColorFromScreenTool: ToolDefinition {
    public let name = "pick_color_from_screen"
    public let description = "Activate the screen color picker so the user can sample a pixel. Returns immediately; the picker is interactive."
    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        await MainActor.run {
            ColorPickerManager.shared.startColorPicking()
        }
        return "Color picker activated. Click anywhere on screen to sample a color."
    }
}

// MARK: - Calendar

public struct ReadMetamorphiaCalendarTool: ToolDefinition {
    public let name = "read_metamorphia_calendar"
    public let description = """
    Check the user's Apple Calendar across all their calendars. Pass the range \
    the user actually asked about: `end_date` for an explicit span ("in August" \
    → date 2026-08-01, end_date 2026-08-31), or `days` for a rolling window. \
    Both default to a 7-day window, which is NOT a month — if the user asked \
    about a month, a quarter, or "the rest of the year", you must say so in the \
    arguments or the answer will be wrong. The result opens with a SCOPE line \
    stating exactly which dates were examined; never describe the events as \
    covering more than that. Requests calendar permission on first use. Each \
    event line ends with its id — pass that id to update_calendar_event or \
    delete_calendar_event to change or remove the event.
    """
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "date": JSONSchema.string(description: "First day to check, YYYY-MM-DD. Defaults to today."),
            "end_date": JSONSchema.string(description: "Last day to check, YYYY-MM-DD, inclusive. Use this whenever the user names a period. Overrides `days`."),
            "days": JSONSchema.number(description: "Rolling window length from `date`, 1–366. Defaults to 7. Ignored when `end_date` is given."),
        ])
    }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = (try? parseArguments(arguments)) ?? [:]
        let calendar = Calendar.current
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd"
        parser.timeZone = .current

        let windowStart: Date
        if let dateString = args["date"] as? String, !dateString.isEmpty {
            guard let parsed = parser.date(from: dateString) else {
                return "Could not parse date '\(dateString)' — pass it as YYYY-MM-DD."
            }
            windowStart = calendar.startOfDay(for: parsed)
        } else {
            windowStart = calendar.startOfDay(for: Date())
        }

        // `end_date` is inclusive and wins over `days`, so "in August" is one
        // unambiguous call rather than a day count the model has to get right.
        let dayCount: Int
        if let endString = args["end_date"] as? String, !endString.isEmpty {
            guard let parsedEnd = parser.date(from: endString) else {
                return "Could not parse end_date '\(endString)' — pass it as YYYY-MM-DD."
            }
            let spanned = calendar.dateComponents(
                [.day],
                from: windowStart,
                to: calendar.startOfDay(for: parsedEnd)
            ).day ?? 0
            guard spanned >= 0 else {
                return "end_date must not fall before date."
            }
            dayCount = min(spanned + 1, 366)
        } else {
            let requestedDays = (args["days"] as? Int) ?? (args["days"] as? Double).map(Int.init) ?? 7
            dayCount = min(max(requestedDays, 1), 366)
        }

        guard let windowEnd = calendar.date(byAdding: .day, value: dayCount, to: windowStart) else {
            return "Could not compute the date range."
        }

        let manager = await MainActor.run { CalendarManager.shared }
        guard let events = await manager.queryEvents(from: windowStart, to: windowEnd) else {
            return "Calendar access is not granted. Ask the user to allow it in System Settings → Privacy & Security → Calendars (or via Metamorphia Settings → Calendar), then try again."
        }

        let dayLabel = DateFormatter()
        dayLabel.dateFormat = "EEE MMM d"
        let timeLabel = DateFormatter()
        timeLabel.dateFormat = "HH:mm"
        let lastDay = windowEnd.addingTimeInterval(-1)
        let rangeText = dayCount == 1
            ? "\(parser.string(from: windowStart)) (1 day)"
            : "\(parser.string(from: windowStart)) → \(parser.string(from: lastDay)) (\(dayCount) days)"

        let shown = 40
        let lines = events.prefix(shown).map { event -> String in
            let day = dayLabel.string(from: event.start)
            let time = event.isAllDay
                ? "all day"
                : "\(timeLabel.string(from: event.start))–\(timeLabel.string(from: event.end))"
            var line = "• \(day) · \(time) · \(event.title) [\(event.calendar.title)]"
            if let location = event.location, !location.isEmpty {
                line += " @ \(location)"
            }
            if case .event = event.type {
                line += " (id: \(event.id))"
            }
            return line
        }

        return ToolResultScope(
            searched: "\(rangeText), all calendars",
            found: events.count,
            shown: lines.count,
            excluded: "any date outside \(rangeText)"
        ).report(lines, empty: "No events in this range.")
    }
}

// MARK: - System Stats

public struct GetSystemStatsTool: ToolDefinition {
    public let name = "get_metamorphia_system_stats"
    public let description = "Return current CPU, GPU, memory, network, and disk stats from Metamorphia's stats monitor."
    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let snapshot: String = await MainActor.run {
            let s = StatsManager.shared
            return """
            CPU: \(String(format: "%.1f", s.cpuUsage))%
            Memory: \(String(format: "%.1f", s.memoryUsage))%
            GPU: \(String(format: "%.1f", s.gpuUsage))%
            Network ↓ \(String(format: "%.2f", s.networkDownload)) MB/s · ↑ \(String(format: "%.2f", s.networkUpload)) MB/s
            Disk read \(String(format: "%.2f", s.diskRead)) MB/s · write \(String(format: "%.2f", s.diskWrite)) MB/s
            """
        }
        return snapshot
    }
}

// MARK: - Graphing

public struct PlotFunctionTool: ToolDefinition {
    public let name = "plot_function"
    public let description = "Render a graph of a mathematical function of x, e.g. 'sin(x)' or 'x^2 - 3x + 2'. Opens the graph in the command bar result."
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "expression": JSONSchema.string(description: "Function of x to plot, e.g. 'sin(x)'"),
            "x_min": JSONSchema.number(description: "Optional lower x bound (default -10)"),
            "x_max": JSONSchema.number(description: "Optional upper x bound (default 10)"),
        ], required: ["expression"])
    }
    /// App bootstrap wires this to seed a `.functionGraph` rich turn.
    public static var present: (@Sendable (_ spec: FunctionGraphSpec) async -> Void)?
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let expr = try requiredString("expression", from: args)
        guard let spec = FunctionDetector.detect(in: expr)
               ?? FunctionDetector.detect(in: "y = \(expr)") else {
            return "Could not parse '\(expr)' as a function of x."
        }
        await Self.present?(spec)
        return "Plotted \(expr)."
    }
}

// MARK: - LaTeX

public struct RenderLatexTool: ToolDefinition {
    public let name = "render_latex"
    public let description = "Render a LaTeX math expression and show it in the command bar result. Use for equations the user wants typeset."
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "latex": JSONSchema.string(description: "LaTeX source, e.g. '\\\\int_0^1 x^2 dx'"),
        ], required: ["latex"])
    }
    /// App bootstrap wires this to seed a `.latexMath` rich turn (M2 dependency).
    public static var present: (@Sendable (_ latex: String) async -> Void)?
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let latex = try requiredString("latex", from: args)
        await Self.present?(latex)
        return "Rendered LaTeX: \(latex)"
    }
}

// MARK: - Scratchpad

/// Tiny `@MainActor` backing store for the agent scratchpad.
/// Persisted via `Defaults[.scratchpadContents]`.
@MainActor
public final class ScratchpadStore {
    public static let shared = ScratchpadStore()
    private init() {}

    public var contents: String {
        get { Defaults[.scratchpadContents] }
    }

    public func append(_ text: String) {
        let current = Defaults[.scratchpadContents]
        Defaults[.scratchpadContents] = current.isEmpty ? text : current + "\n" + text
    }

    public func clear() {
        Defaults[.scratchpadContents] = ""
    }
}

public struct WriteScratchpadTool: ToolDefinition {
    public let name = "write_scratchpad"
    public let description = "Append text to the user's scratchpad — a transient free-text buffer for working notes."
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "text": JSONSchema.string(description: "Text to append"),
        ], required: ["text"])
    }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let text = try requiredString("text", from: args)
        await MainActor.run { ScratchpadStore.shared.append(text) }
        return "Appended \(text.count) chars to scratchpad."
    }
}

public struct ReadScratchpadTool: ToolDefinition {
    public let name = "read_scratchpad"
    public let description = "Read the current contents of the user's scratchpad buffer."
    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let body = await MainActor.run { ScratchpadStore.shared.contents }
        return body.isEmpty ? "Scratchpad is empty." : body
    }
}

// MARK: - App Control

public struct OpenTabTool: ToolDefinition {
    public let name = "open_tab"
    public let description = "Switch the notch to a specific tab/view (home, shelf, timer, stats, color_picker, notes, clipboard, terminal, markets, news, retrace)."
    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "tab": JSONSchema.enumString(
                description: "Which tab to show",
                values: ["home", "shelf", "timer", "stats", "color_picker", "notes", "clipboard", "terminal", "markets", "news", "retrace"]
            ),
        ], required: ["tab"])
    }
    public init() {}
    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let raw = try requiredString("tab", from: args)
        let view: NotchViews? = {
            switch raw {
            case "home":         return .home
            case "shelf":        return .shelf
            case "timer":        return .timer
            case "stats":        return .stats
            case "color_picker": return .colorPicker
            case "notes":        return .notes
            case "clipboard":    return .clipboard
            case "terminal":     return .terminal
            case "markets":      return .markets
            case "news":         return .news
            case "retrace":      return .retrace
            default:             return nil
            }
        }()
        guard let view else { return "Unknown tab '\(raw)'." }
        await MainActor.run { MetamorphiaViewCoordinator.shared.currentView = view }
        // Re-read after set: minimalistic UI may revert non-home/commandBar tabs.
        let actual = await MainActor.run { MetamorphiaViewCoordinator.shared.currentView }
        if actual == view {
            return "Opened \(raw) tab."
        } else {
            return "Could not switch to \(raw) tab (minimalistic UI is active)."
        }
    }
}

// MARK: - Registrar

public enum MetamorphiaTools {
    public static let allTools: [(tool: any ToolDefinition, category: ToolCategory)] = [
        (StartTimerTool(), .productivity),
        (ListActiveTimersTool(), .productivity),
        (CancelTimerTool(), .productivity),
        (ReadClipboardHistoryTool(), .clipboardHistory),
        (SearchClipboardHistoryTool(), .clipboardHistory),
        (AppendNoteTool(), .productivity),
        (ReadRecentNotesTool(), .productivity),
        (AddToShelfTool(), .files),
        (ListShelfTool(), .files),
        (PickColorFromScreenTool(), .productivity),
        (ReadMetamorphiaCalendarTool(), .productivity),
        (GetSystemStatsTool(), .systemInfo),
        (PlotFunctionTool(), .productivity),
        (RenderLatexTool(), .productivity),
        (WriteScratchpadTool(), .productivity),
        (ReadScratchpadTool(), .productivity),
        (OpenTabTool(), .appControl),
    ]

    public static func register(into registry: ToolRegistry) {
        registry.register(allTools)
    }
}
