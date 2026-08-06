/*
 * Metamorphia
 * The agent's self-orchestration runner.
 *
 * Fires `ScheduledTaskStore` tasks when they come due — one at a time, on a
 * dedicated `AgentLoop` (never the user's: `submit()` starts by cancelling
 * whatever is in flight on its loop), gated by an unattended safety policy
 * that can never show a modal, and delivering every result through
 * `BackgroundResultQueue` so the user finds out without being interrupted.
 *
 * Timing is wall-clock, not timer arithmetic: `Timer`s don't fire during
 * sleep and coalesce to one fire on wake, so due-ness is always recomputed
 * from the store's persisted `nextFireAt` — on the 60 s tick, on launch, and
 * on every wake (the catch-up path). `claimDue` advances schedules BEFORE the
 * run (mark-before-run), so a crash never double-fires.
 *
 * Started by `MetamorphiaBootstrap.configure()`.
 */

import AppKit
import Foundation
import MetamorphiaAgentKit

// MARK: - Unattended safety gate

/// Wraps the app's real gate but swaps the modal for a denial: identical tier
/// resolution and standing "Always Allow" grants, no NSAlert. Scheduled runs
/// route every tool call through this via their scoped `ToolRegistry`.
final class UnattendedSafetyGate: ToolSafetyGate, @unchecked Sendable {
    private let base: MetamorphiaToolSafetyGate

    init(base: MetamorphiaToolSafetyGate) {
        self.base = base
    }

    func register(toolName: String, tier: ToolRiskTier) {
        base.register(toolName: toolName, tier: tier)
    }

    func checkPermission(toolName: String, arguments: String) async -> ToolPermissionDecision {
        await base.checkPermissionUnattended(toolName: toolName, arguments: arguments)
    }
}

// MARK: - AgentScheduler

@MainActor
final class AgentScheduler {
    static let shared = AgentScheduler()

    /// Fire-time prompt builders for seeded routines, keyed by `routineKey` —
    /// so a routine's prompt can carry today's date instead of the date it was
    /// seeded. Registered at bootstrap alongside the seed.
    private var routinePromptBuilders: [String: () -> String] = [:]

    /// Routines fired long after their slot (lid was closed all morning) are
    /// skipped, not run stale: a morning brief at 4 pm is noise.
    private static let routineStaleness: TimeInterval = 3.5 * 3600
    private static let tickInterval: TimeInterval = 60

    private var store: ScheduledTaskStore?
    private var loop: AgentLoop?
    private var costTracker: CostTracker?
    private var timer: Timer?
    private var inFlight: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

    private init() {}

    func registerRoutinePrompt(key: String, builder: @escaping () -> String) {
        routinePromptBuilders[key] = builder
    }

    func start(store: ScheduledTaskStore, loop: AgentLoop, costTracker: CostTracker?) {
        stop()
        self.store = store
        self.loop = loop
        self.costTracker = costTracker

        let timer = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        let center = NSWorkspace.shared.notificationCenter
        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.cancelInFlightRun() }
        }

        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        let center = NSWorkspace.shared.notificationCenter
        if let wakeObserver { center.removeObserver(wakeObserver) }
        if let sleepObserver { center.removeObserver(sleepObserver) }
        wakeObserver = nil
        sleepObserver = nil
        cancelInFlightRun()
    }

    private func cancelInFlightRun() {
        inFlight?.cancel()
        inFlight = nil
        Task { await loop?.cancelInFlight() }
    }

    // MARK: - Tick

    private func tick() {
        BackgroundResultQueue.shared.flushIfAllowed()
        // Strictly serial: one unattended run at a time; overflow drains on
        // subsequent ticks.
        guard inFlight == nil, let store else { return }
        guard let task = store.claimDue(now: Date(), limit: 1).first else { return }

        inFlight = Task { @MainActor [weak self] in
            await self?.run(task)
            self?.inFlight = nil
        }
    }

    // MARK: - Run

    private func run(_ task: ScheduledAgentTask) async {
        guard let store, let loop else { return }

        // Pre-flight: shared daily budget. The skip is recorded, so it shows
        // in list_scheduled_tasks rather than vanishing.
        if let costTracker, costTracker.isOverDailyBudget() {
            store.recordOutcome(id: task.id, .init(
                ranAt: Date(), success: false,
                summary: "skipped: over the daily AI budget"
            ))
            return
        }

        // Pre-flight: routine staleness + same-day double-fire guard.
        if task.routineKey != nil {
            if case .daily(let hour, let minute) = task.recurrence {
                let slot = Calendar.current.date(
                    bySettingHour: hour, minute: minute, second: 0, of: Date()
                ) ?? Date()
                if Date().timeIntervalSince(slot) > Self.routineStaleness {
                    store.recordOutcome(id: task.id, .init(
                        ranAt: Date(), success: false,
                        summary: "skipped: fired too long after its \(hour):\(String(format: "%02d", minute)) slot"
                    ))
                    return
                }
            }
            if let last = task.lastOutcome, last.success,
               Calendar.current.isDate(last.ranAt, inSameDayAs: Date()) {
                return // wake-storm double fire; already ran today
            }
        }

        let prompt = task.routineKey.flatMap { routinePromptBuilders[$0]?() } ?? task.prompt
        let systemPrompt = MetamorphiaIntentEngine.defaultSystemPrompt + """
        \n\nThis is an unattended scheduled run — the user is not watching and \
        cannot answer questions. Never ask; decide. If a tool is blocked or \
        denied, do what you can without it and say what was skipped. Keep the \
        final answer short and self-contained: it will be shown as a small \
        notch card and a transcript entry the user reads later.
        """

        let previousMessages: [ChatMessage]
        if let sid = task.sessionId {
            previousMessages = await loop.loadMessages(sessionId: sid)
        } else {
            previousMessages = []
        }

        AgentExecutionContext.isHeadless = true
        defer { AgentExecutionContext.isHeadless = false }

        let outcome = await loop.submit(
            command: prompt,
            systemPrompt: systemPrompt,
            previousMessages: previousMessages,
            runSessionId: task.sessionId
        )

        guard !outcome.wasCancelled else {
            store.recordOutcome(id: task.id, .init(
                ranAt: Date(), success: false, summary: "cancelled (system went to sleep)"
            ))
            return
        }

        let text = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let failed = text.isEmpty
        let summary = Self.oneLine(from: text, fallback: failed ? "the run produced no answer" : task.title)
        store.recordOutcome(id: task.id, .init(ranAt: Date(), success: !failed, summary: summary))

        // Failures deliver too — an error the user never sees is worse than
        // a quiet card.
        BackgroundResultQueue.shared.enqueue(BackgroundResult(
            taskTitle: task.title,
            body: failed ? "The scheduled run finished without an answer." : text,
            summary: summary,
            richContent: await routineRichContent(for: task),
            isError: failed,
            routineKey: task.routineKey,
            createdAt: Date()
        ))
    }

    /// Routine results can carry a structured card. Morning triage lights up
    /// the `.morningBrief` renderer with assembler data; the LLM's narrative
    /// stays in the turn text.
    private func routineRichContent(for task: ScheduledAgentTask) async -> RichTurnContent? {
        guard task.routineKey == MorningTriageRoutine.key else { return nil }
        return .morningBrief(await MorningBriefAssembler.shared.assembleForToday())
    }

    /// "Summary: …" line if the model provided one, else the first line, else
    /// the fallback — capped for the chip/card.
    private static func oneLine(from text: String, fallback: String) -> String {
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if let summaryLine = lines.first(where: { $0.lowercased().hasPrefix("summary:") }) {
            let stripped = summaryLine.dropFirst("summary:".count)
                .trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty { return String(stripped.prefix(120)) }
        }
        let first = lines.first(where: { !$0.isEmpty }) ?? fallback
        return String(first.prefix(120))
    }
}
