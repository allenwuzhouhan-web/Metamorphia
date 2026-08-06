/*
 * Metamorphia
 * The morning triage routine.
 *
 * The one built-in standing routine: every morning the agent reads the inbox
 * and the day's calendar, headlessly, and leaves a short briefing — a
 * transcript turn with the `.morningBrief` rich card, a Pulse chip, and (when
 * the user isn't protected) a notch card. Report-only by design: the
 * unattended safety gate would allow draft-tier tools, but the routine's
 * prompt keeps it to reading until the user asks for more.
 *
 * Seeded idempotently at bootstrap; the prompt is rebuilt at fire time so it
 * always carries today's date.
 */

import Defaults
import Foundation
import MetamorphiaAgentKit

extension Defaults.Keys {
    /// Master switch for the morning triage routine. Flipping it off disables
    /// the seeded task; flipping it back on re-enables at the next launch.
    static let morningTriageEnabled = Key<Bool>("scheduler.morningTriageEnabled", default: true)

    /// Fire hour/minute (local time) for the routine.
    static let morningTriageHour = Key<Int>("scheduler.morningTriageHour", default: 8)
    static let morningTriageMinute = Key<Int>("scheduler.morningTriageMinute", default: 30)
}

enum MorningTriageRoutine {
    static let key = "morning.triage"
    static let sessionId = "routine.morning-triage"

    /// Rebuilt at fire time so the date is today's, not seed day's.
    static func prompt() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMMM d"
        let today = formatter.string(from: Date())
        return """
        It is \(today). Prepare my morning triage. \
        (1) Check the mail inbox for unread messages (list_mail_inbox with \
        unread_only) and name anything that looks like it needs a reply or \
        action, with sender and subject. \
        (2) Read today's calendar (read_metamorphia_calendar for today only) \
        and list the day's events with times; point out conflicts or an early \
        start. \
        (3) If any unread mail mentions an event, deadline, or date, check \
        the calendar for THAT date too and say whether it collides with \
        anything already scheduled. \
        (4) End with a 2–3 line overview starting exactly with "Summary:". \
        Report only — do not reply to, send, create, or change anything.
        """
    }

    /// Idempotent seed + fire-time prompt registration. Called at bootstrap
    /// after the store and scheduler exist.
    @MainActor
    static func install(store: ScheduledTaskStore, scheduler: AgentScheduler) {
        let hour = Defaults[.morningTriageHour]
        let minute = Defaults[.morningTriageMinute]

        store.seedRoutineIfMissing(ScheduledAgentTask(
            title: "Morning triage",
            prompt: prompt(), // placeholder; the scheduler rebuilds at fire time
            recurrence: .daily(hour: hour, minute: minute),
            nextFireAt: ScheduledTaskStore.nextDailyFire(after: Date(), hour: hour, minute: minute),
            origin: .system,
            routineKey: key,
            sessionId: sessionId
        ))

        // Re-anchor ONLY when Settings moved the time — an unconditional
        // reschedule would advance a due-but-missed fire (Mac asleep at 8:30,
        // launched at 9:00) past today and swallow the catch-up run.
        if let task = store.tasks.first(where: { $0.routineKey == key }),
           case .daily(let storedHour, let storedMinute) = task.recurrence,
           storedHour != hour || storedMinute != minute {
            store.rescheduleRoutine(key: key, recurrence: .daily(hour: hour, minute: minute))
        }

        // The master switch only disables; it never re-enables a routine the
        // user cancelled via cancel_scheduled_task.
        if !Defaults[.morningTriageEnabled],
           let task = store.tasks.first(where: { $0.routineKey == key }), task.isEnabled {
            _ = store.cancel(id: task.id)
        }

        scheduler.registerRoutinePrompt(key: key) { prompt() }
    }
}
