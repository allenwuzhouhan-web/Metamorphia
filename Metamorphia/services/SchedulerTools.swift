/*
 * Metamorphia
 * Self-scheduling tools.
 *
 * The agent's handle on its own future: schedule a one-off or daily task,
 * list what's pending, cancel one. Backed by `ScheduledTaskStore`; fired by
 * `AgentScheduler` with nobody at the keyboard, which is why
 * `schedule_agent_task` insists on a self-contained prompt.
 *
 * Registered by `MetamorphiaBootstrap.configure()`.
 */

import Foundation
import MetamorphiaAgentKit

public struct ScheduleAgentTaskTool: ToolDefinition {
    public let name = "schedule_agent_task"
    public let description = """
    Schedule yourself to run a task later — "check X at 3pm", "every morning \
    do Y". The run happens with nobody watching and NO memory of this \
    conversation, so write the prompt self-contained (include names, paths, \
    and what to report). Resolve relative times ("in 2 hours", "tomorrow \
    morning") to an absolute local 'YYYY-MM-DD HH:mm' before calling. The \
    result reaches the user as a quiet notch card when it finishes.
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "title": JSONSchema.string(description: "Short label shown on the result card, e.g. 'Wire transfer check'."),
            "prompt": JSONSchema.string(description: "The self-contained instruction to run at fire time."),
            "at": JSONSchema.string(description: "When to run: 'YYYY-MM-DD HH:mm' (or 'YYYY-MM-DD' for 09:00 that day). Must be in the future."),
            "repeat": JSONSchema.enumString(
                description: "Recurrence. Defaults to none (run once).",
                values: ["none", "daily"]
            ),
        ], required: ["title", "prompt", "at"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let title = try requiredString("title", from: args)
        let prompt = try requiredString("prompt", from: args)
        let atString = try requiredString("at", from: args)

        guard var fireAt = AgentDateParsing.parse(atString) else {
            return "Error: could not read '\(atString)' as a date. Use YYYY-MM-DD or 'YYYY-MM-DD HH:mm'."
        }
        if !AgentDateParsing.includesTime(atString) {
            fireAt = Calendar.current.date(
                bySettingHour: 9, minute: 0, second: 0, of: fireAt
            ) ?? fireAt
        }

        let repeats = (args["repeat"] as? String) == "daily"
        let recurrence: ScheduledAgentTask.Recurrence
        if repeats {
            let comps = Calendar.current.dateComponents([.hour, .minute], from: fireAt)
            recurrence = .daily(hour: comps.hour ?? 9, minute: comps.minute ?? 0)
            if fireAt <= Date() {
                fireAt = ScheduledTaskStore.nextDailyFire(
                    after: Date(), hour: comps.hour ?? 9, minute: comps.minute ?? 0
                )
            }
        } else {
            recurrence = .once
            guard fireAt > Date() else {
                return "Error: '\(atString)' is in the past — resolve the time the user meant and pass a future 'YYYY-MM-DD HH:mm'."
            }
        }

        let task = ScheduledAgentTask(
            title: title,
            prompt: prompt,
            recurrence: recurrence,
            nextFireAt: fireAt,
            origin: .agent
        )
        await MainActor.run { ScheduledTaskStore.shared.add(task) }

        let formatter = DateFormatter()
        formatter.dateFormat = "EEE MMM d HH:mm"
        let cadence = repeats ? ", then daily" : ""
        return "Scheduled “\(title)” for \(formatter.string(from: fireAt))\(cadence) — id \(task.id.uuidString.prefix(8))."
    }
}

public struct ListScheduledTasksTool: ToolDefinition {
    public let name = "list_scheduled_tasks"
    public let description = "List the tasks you have scheduled for yourself — next fire time, recurrence, last outcome, and the id cancel_scheduled_task accepts."

    public var parameters: [String: Any] { JSONSchema.object(properties: [:]) }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let (enabled, total) = await MainActor.run {
            (ScheduledTaskStore.shared.enabledTasks, ScheduledTaskStore.shared.tasks.count)
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE MMM d HH:mm"
        let lines = enabled.map { task -> String in
            var line = "• \(task.title) — next \(formatter.string(from: task.nextFireAt))"
            if case .daily = task.recurrence { line += " (daily)" }
            if let last = task.lastOutcome {
                line += " — last: \(last.success ? "✓" : "✗") \(last.summary)"
            }
            line += " [id \(task.id.uuidString.prefix(8))]"
            return line
        }
        return ToolResultScope(
            searched: "the agent's scheduled-task list",
            found: enabled.count,
            shown: lines.count,
            excluded: total > enabled.count ? "\(total - enabled.count) disabled task(s)" : nil
        ).report(lines, empty: "Nothing is scheduled.")
    }
}

public struct CancelScheduledTaskTool: ToolDefinition {
    public let name = "cancel_scheduled_task"
    public let description = "Cancel a scheduled task by the id from list_scheduled_tasks (8-char prefix is enough) or its exact title. Built-in routines are disabled rather than deleted."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "id": JSONSchema.string(description: "Task id (or id prefix) from list_scheduled_tasks, or the exact task title."),
        ], required: ["id"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let reference = try requiredString("id", from: args)
        return await MainActor.run {
            let store = ScheduledTaskStore.shared
            guard let task = store.resolve(reference: reference) else {
                return "Error: no scheduled task matches '\(reference)' — run list_scheduled_tasks for current ids."
            }
            switch store.cancel(id: task.id) {
            case .deleted(let removed):
                return "Cancelled “\(removed.title)”."
            case .disabled(let routine):
                return "Disabled the “\(routine.title)” routine — it won't run again until re-enabled."
            case nil:
                return "Error: no scheduled task matches '\(reference)'."
            }
        }
    }
}

// MARK: - Registration

public enum SchedulerTools {
    public static let allTools: [(tool: any ToolDefinition, category: ToolCategory)] = [
        (ScheduleAgentTaskTool(), .scheduler),
        (ListScheduledTasksTool(), .scheduler),
        (CancelScheduledTaskTool(), .scheduler),
    ]

    public static func register(into registry: ToolRegistry) {
        registry.register(allTools)
    }
}
