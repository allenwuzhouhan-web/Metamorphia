/*
 * Metamorphia
 * Calendar write tools.
 *
 * The agent's write access to Apple Calendar: create, update, and delete
 * events through EventKit via `CalendarManager`, which owns the long-lived
 * store and refreshes the notch UI after every successful write. Event ids
 * come from `read_metamorphia_calendar` output — the model chains read → write;
 * there is deliberately no fuzzy title matching here.
 *
 * Attendees are the one thing EventKit cannot do (no public EKAttendee
 * initializer), so `create_calendar_event` attaches invitees through a
 * Calendar.app AppleScript after the EventKit save, and falls back to opening
 * the event in Calendar when that fails. It never claims "invited" unless the
 * script confirmed it.
 *
 * Registered by `MetamorphiaBootstrap.configure()`.
 */

import Foundation
import AppKit
import EventKit
import MetamorphiaAgentKit

public struct CreateCalendarEventTool: ToolDefinition {
    public let name = "create_calendar_event"
    public let description = """
    Create an event in the user's Apple Calendar. Resolve relative dates \
    ("tomorrow 3pm") to an absolute 'YYYY-MM-DD HH:mm' before calling. \
    Returns the new event's id, which update_calendar_event and \
    delete_calendar_event accept. Optionally invite attendees by email.
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "title": JSONSchema.string(description: "Event title."),
            "start": JSONSchema.string(description: "Start, 'YYYY-MM-DD HH:mm' (or 'YYYY-MM-DD' for all-day)."),
            "end": JSONSchema.string(description: "Optional end, same format. Overrides duration_minutes."),
            "duration_minutes": JSONSchema.integer(description: "Length in minutes when `end` is omitted (default 60)."),
            "calendar": JSONSchema.string(description: "Calendar name to create in. Omit for the default calendar."),
            "location": JSONSchema.string(description: "Optional location."),
            "notes": JSONSchema.string(description: "Optional notes."),
            "all_day": JSONSchema.boolean(description: "Make it an all-day event."),
            "attendees": JSONSchema.array(
                items: JSONSchema.string(description: "Attendee email address."),
                description: "Optional invitee email addresses."
            ),
        ], required: ["title", "start"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let title = try requiredString("title", from: args)
        let startString = try requiredString("start", from: args)
        guard let start = AgentDateParsing.parse(startString) else {
            return "Error: could not read '\(startString)' as a date. Use YYYY-MM-DD or 'YYYY-MM-DD HH:mm'."
        }

        let allDay = (args["all_day"] as? Bool) ?? !AgentDateParsing.includesTime(startString)
        let end: Date
        if let endString = args["end"] as? String, !endString.isEmpty {
            guard let parsedEnd = AgentDateParsing.parse(endString) else {
                return "Error: could not read '\(endString)' as a date. Use YYYY-MM-DD or 'YYYY-MM-DD HH:mm'."
            }
            guard parsedEnd > start else { return "Error: end must be after start." }
            end = parsedEnd
        } else if allDay {
            end = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: start)) ?? start
        } else {
            let minutes = max(optionalInt("duration_minutes", from: args) ?? 60, 1)
            end = start.addingTimeInterval(TimeInterval(minutes * 60))
        }

        let spec = EventWriteSpec(
            title: title,
            start: allDay ? Calendar.current.startOfDay(for: start) : start,
            end: end,
            calendarName: args["calendar"] as? String,
            location: args["location"] as? String,
            notes: args["notes"] as? String,
            isAllDay: allDay
        )

        let manager = await MainActor.run { CalendarManager.shared }
        let created: CreatedEvent
        switch await manager.createEvent(spec) {
        case .success(let event): created = event
        case .failure(let error): return "Error: \(error.localizedDescription)"
        }

        let when = CalendarWriteFormat.range(start: spec.start, end: end, allDay: allDay)
        var summary = "Created “\(title)” \(when) in \(created.calendarTitle) (id: \(created.id))."

        let attendees = (args["attendees"] as? [Any])?.compactMap { $0 as? String }
            .filter { !$0.isEmpty } ?? []
        if !attendees.isEmpty {
            let inviteNote = await CalendarInvites.attach(
                attendees: attendees,
                to: created,
                eventTitle: title
            )
            summary += " " + inviteNote
        }
        return summary
    }
}

public struct UpdateCalendarEventTool: ToolDefinition {
    public let name = "update_calendar_event"
    public let description = """
    Change an existing Apple Calendar event — retitle, move, resize, relocate, \
    or move it to another calendar. Pass the id from read_metamorphia_calendar \
    or create_calendar_event. For a recurring event, pass occurrence_date for \
    the instance you mean and span "this_event" (default) or "future_events".
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "event_id": JSONSchema.string(description: "Event id from read_metamorphia_calendar."),
            "occurrence_date": JSONSchema.string(description: "For recurring events: the day of the occurrence to anchor, YYYY-MM-DD."),
            "title": JSONSchema.string(description: "New title."),
            "start": JSONSchema.string(description: "New start, 'YYYY-MM-DD HH:mm'. Keeps the event's length unless `end` is also given."),
            "end": JSONSchema.string(description: "New end, 'YYYY-MM-DD HH:mm'."),
            "location": JSONSchema.string(description: "New location."),
            "notes": JSONSchema.string(description: "New notes."),
            "calendar": JSONSchema.string(description: "Move the event to this calendar."),
            "span": JSONSchema.enumString(
                description: "For recurring events: change just this occurrence or this and all future ones. Defaults to this_event.",
                values: ["this_event", "future_events"]
            ),
        ], required: ["event_id"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let id = try requiredString("event_id", from: args)

        var changes = EventChanges()
        changes.title = args["title"] as? String
        changes.location = args["location"] as? String
        changes.notes = args["notes"] as? String
        changes.calendarName = args["calendar"] as? String
        for (key, path) in [("start", \EventChanges.start), ("end", \EventChanges.end)] {
            guard let string = args[key] as? String, !string.isEmpty else { continue }
            guard let date = AgentDateParsing.parse(string) else {
                return "Error: could not read '\(string)' as a date. Use YYYY-MM-DD or 'YYYY-MM-DD HH:mm'."
            }
            changes[keyPath: path] = date
        }
        if changes.title == nil, changes.start == nil, changes.end == nil,
           changes.location == nil, changes.notes == nil, changes.calendarName == nil {
            return "Error: nothing to change — pass at least one of title/start/end/location/notes/calendar."
        }

        let occurrence = (args["occurrence_date"] as? String).flatMap(AgentDateParsing.parse)
        let span: EKSpan = (args["span"] as? String) == "future_events" ? .futureEvents : .thisEvent

        let manager = await MainActor.run { CalendarManager.shared }
        switch await manager.updateEvent(id: id, occurrenceDate: occurrence, span: span, changes: changes) {
        case .success(let title):
            let scope = span == .futureEvents ? " (this and all future occurrences)" : ""
            return "Updated “\(title)”\(scope)."
        case .failure(let error):
            return "Error: \(error.localizedDescription)"
        }
    }
}

public struct DeleteCalendarEventTool: ToolDefinition {
    public let name = "delete_calendar_event"
    public let description = """
    Delete an Apple Calendar event. Pass the id from read_metamorphia_calendar. \
    For a recurring event, pass occurrence_date and span "this_event" (default, \
    removes one occurrence) or "future_events" (removes it and everything after).
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "event_id": JSONSchema.string(description: "Event id from read_metamorphia_calendar."),
            "occurrence_date": JSONSchema.string(description: "For recurring events: the day of the occurrence to remove, YYYY-MM-DD."),
            "span": JSONSchema.enumString(
                description: "For recurring events: remove just this occurrence or this and all future ones. Defaults to this_event.",
                values: ["this_event", "future_events"]
            ),
        ], required: ["event_id"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let id = try requiredString("event_id", from: args)
        let occurrence = (args["occurrence_date"] as? String).flatMap(AgentDateParsing.parse)
        let span: EKSpan = (args["span"] as? String) == "future_events" ? .futureEvents : .thisEvent

        let manager = await MainActor.run { CalendarManager.shared }
        switch await manager.deleteEvent(id: id, occurrenceDate: occurrence, span: span) {
        case .success(let title):
            let scope = span == .futureEvents ? " and all future occurrences" : ""
            return "Deleted “\(title)”\(scope)."
        case .failure(let error):
            return "Error: \(error.localizedDescription)"
        }
    }
}

// MARK: - Attendee invitations (Calendar.app)

private enum CalendarInvites {
    /// Attach invitees to a just-created event via Calendar.app scripting,
    /// which — unlike EventKit — can add attendees and lets the account sync
    /// send the invitations. Retries once for store→Calendar sync lag. On
    /// failure, opens the event in Calendar so the user can invite by hand,
    /// and says so.
    static func attach(attendees: [String], to event: CreatedEvent, eventTitle: String) async -> String {
        guard let uid = event.externalId, !uid.isEmpty else {
            await openInCalendar(event)
            return "Could not attach attendees automatically (the event has no scripting uid) — opened it in Calendar so you can add invitees."
        }

        let lines = attendees.map {
            "make new attendee at end of attendees of theEvent with properties {email:\"\(AppleScriptEscaping.escape($0))\"}"
        }.joined(separator: "\n        ")
        let script = """
        try
            tell application "Calendar"
                tell calendar "\(AppleScriptEscaping.escape(event.calendarTitle))"
                    set theEvent to first event whose uid is "\(AppleScriptEscaping.escape(uid))"
                    \(lines)
                end tell
            end tell
            return "ok"
        on error errMsg
            return "failed: " & errMsg
        end try
        """

        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            let reply = await AppleScriptHelper.runOutOfProcess(script, timeoutSeconds: 30)
            if reply.output?.trimmingCharacters(in: .whitespacesAndNewlines) == "ok" {
                let list = attendees.joined(separator: ", ")
                return "Added \(attendees.count == 1 ? "attendee" : "attendees") \(list) via Calendar — invitations go out when the calendar syncs."
            }
        }

        await openInCalendar(event)
        return "Could not attach attendees automatically — opened the event in Calendar so you can add invitees."
    }

    @MainActor
    private static func openInCalendar(_ event: CreatedEvent) {
        guard let encoded = event.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "ical://ekevent/\(encoded)?method=show&options=more")
        else { return }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Formatting

private enum CalendarWriteFormat {
    static func range(start: Date, end: Date, allDay: Bool) -> String {
        let day = DateFormatter()
        day.dateFormat = "EEE MMM d"
        if allDay { return "on \(day.string(from: start)) (all day)" }
        let time = DateFormatter()
        time.dateFormat = "HH:mm"
        return "on \(day.string(from: start)) \(time.string(from: start))–\(time.string(from: end))"
    }
}

// MARK: - Registration

public enum CalendarWriteTools {
    public static let allTools: [(tool: any ToolDefinition, category: ToolCategory)] = [
        (CreateCalendarEventTool(), .scheduler),
        (UpdateCalendarEventTool(), .scheduler),
        (DeleteCalendarEventTool(), .scheduler),
    ]

    public static func register(into registry: ToolRegistry) {
        registry.register(allTools)
    }
}
