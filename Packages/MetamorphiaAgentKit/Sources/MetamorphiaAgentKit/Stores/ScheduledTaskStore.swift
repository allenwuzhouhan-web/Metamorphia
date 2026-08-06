import Foundation

/// One piece of future work the agent has scheduled for itself — a one-off
/// self-alarm ("check the wire transfer at 15:00") or a standing routine
/// (morning triage). The prompt must be self-contained: the run that executes
/// it has no memory of the conversation that created it.
public struct ScheduledAgentTask: Codable, Sendable, Identifiable, Hashable {
    public enum Recurrence: Codable, Sendable, Hashable {
        case once
        case daily(hour: Int, minute: Int)
    }

    /// `.agent` tasks were created by the model via `schedule_agent_task` and
    /// may be deleted. `.system` tasks are seeded routines — cancelling one
    /// disables it so the seed stays idempotent across launches.
    public enum Origin: String, Codable, Sendable {
        case agent
        case system
    }

    public struct Outcome: Codable, Sendable, Hashable {
        public let ranAt: Date
        public let success: Bool
        public let summary: String

        public init(ranAt: Date, success: Bool, summary: String) {
            self.ranAt = ranAt
            self.success = success
            self.summary = String(summary.prefix(200))
        }
    }

    public let id: UUID
    public var title: String
    public var prompt: String
    public var recurrence: Recurrence
    public var nextFireAt: Date
    public let createdAt: Date
    public let origin: Origin
    /// Stable key for seeded routines (e.g. "morning.triage") so delivery can
    /// special-case them and seeding stays idempotent.
    public let routineKey: String?
    /// Conversation session the runs thread into; gives routines a durable
    /// transcript via AgentLoop's `runSessionId` persistence.
    public let sessionId: String?
    public var isEnabled: Bool
    public var lastOutcome: Outcome?

    public init(
        id: UUID = UUID(),
        title: String,
        prompt: String,
        recurrence: Recurrence,
        nextFireAt: Date,
        createdAt: Date = Date(),
        origin: Origin = .agent,
        routineKey: String? = nil,
        sessionId: String? = nil,
        isEnabled: Bool = true,
        lastOutcome: Outcome? = nil
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.recurrence = recurrence
        self.nextFireAt = nextFireAt
        self.createdAt = createdAt
        self.origin = origin
        self.routineKey = routineKey
        self.sessionId = sessionId
        self.isEnabled = isEnabled
        self.lastOutcome = lastOutcome
    }
}

/// Durable queue of the agent's self-scheduled work.
///
/// The scheduling *semantics* live here so they are unit-testable:
/// `claimDue` advances `nextFireAt` (or disables a one-off) BEFORE returning —
/// the mark-before-run idiom — so a crash mid-run loses at most one fire and
/// never double-fires, and fires missed across sleep coalesce into a single
/// catch-up run whose next occurrence is always in the future.
@MainActor
public final class ScheduledTaskStore: ObservableObject {

    public static let shared = ScheduledTaskStore()

    @Published public private(set) var tasks: [ScheduledAgentTask] = []

    private let storageURL: URL
    private let writeQueue = DispatchQueue(label: "ScheduledTaskStore.write", qos: .utility)
    private let writeDebounce: TimeInterval
    private var pendingWrite: DispatchWorkItem?

    public init(
        storageURL: URL = ScheduledTaskStore.defaultStorageURL,
        writeDebounce: TimeInterval = 0.5
    ) {
        self.storageURL = storageURL
        self.writeDebounce = writeDebounce
        try? FileManager.default.createDirectory(
            at: storageURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        loadFromDisk()
    }

    public nonisolated static var defaultStorageURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("Metamorphia", isDirectory: true)
            .appendingPathComponent("scheduled_tasks.json")
    }

    // MARK: - Queries

    public var enabledTasks: [ScheduledAgentTask] {
        tasks.filter(\.isEnabled).sorted { $0.nextFireAt < $1.nextFireAt }
    }

    public func task(id: UUID) -> ScheduledAgentTask? {
        tasks.first { $0.id == id }
    }

    /// Resolve the 8-char prefix the tools print, a full UUID string, or an
    /// exact (case-insensitive) title.
    public func resolve(reference: String) -> ScheduledAgentTask? {
        let needle = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        if let exact = tasks.first(where: { $0.id.uuidString.caseInsensitiveCompare(needle) == .orderedSame }) {
            return exact
        }
        let prefixMatches = tasks.filter {
            $0.id.uuidString.lowercased().hasPrefix(needle.lowercased())
        }
        if prefixMatches.count == 1 { return prefixMatches[0] }
        return tasks.first { $0.title.caseInsensitiveCompare(needle) == .orderedSame }
    }

    // MARK: - Mutations

    public func add(_ task: ScheduledAgentTask) {
        tasks.append(task)
        scheduleWrite()
    }

    public enum CancelOutcome {
        case deleted(ScheduledAgentTask)
        case disabled(ScheduledAgentTask)
    }

    /// Agent-created tasks are deleted outright; seeded routines are disabled
    /// so `seedRoutineIfMissing` doesn't resurrect them next launch.
    public func cancel(id: UUID) -> CancelOutcome? {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return nil }
        defer { scheduleWrite() }
        if tasks[idx].origin == .system {
            tasks[idx].isEnabled = false
            return .disabled(tasks[idx])
        }
        let removed = tasks.remove(at: idx)
        return .deleted(removed)
    }

    /// Idempotent by `routineKey`: present (even disabled) → untouched.
    public func seedRoutineIfMissing(_ task: ScheduledAgentTask) {
        guard let key = task.routineKey else {
            assertionFailure("seeded routines need a routineKey")
            return
        }
        guard !tasks.contains(where: { $0.routineKey == key }) else { return }
        tasks.append(task)
        scheduleWrite()
    }

    /// Update a seeded routine's fire time (Settings changed the hour). Keeps
    /// enabled/disabled state.
    public func rescheduleRoutine(key: String, recurrence: ScheduledAgentTask.Recurrence, now: Date = Date()) {
        guard let idx = tasks.firstIndex(where: { $0.routineKey == key }) else { return }
        tasks[idx].recurrence = recurrence
        if case .daily(let hour, let minute) = recurrence {
            tasks[idx].nextFireAt = Self.nextDailyFire(after: now, hour: hour, minute: minute)
        }
        scheduleWrite()
    }

    /// The mark-before-run claim: returns up to `limit` due tasks with their
    /// `nextFireAt` already advanced past `now` (daily) or disabled (once) —
    /// persisted before the caller runs anything.
    public func claimDue(now: Date = Date(), limit: Int) -> [ScheduledAgentTask] {
        guard limit > 0 else { return [] }
        var claimed: [ScheduledAgentTask] = []
        for idx in tasks.indices {
            guard claimed.count < limit else { break }
            guard tasks[idx].isEnabled, tasks[idx].nextFireAt <= now else { continue }
            claimed.append(tasks[idx])
            switch tasks[idx].recurrence {
            case .once:
                tasks[idx].isEnabled = false
            case .daily(let hour, let minute):
                tasks[idx].nextFireAt = Self.nextDailyFire(after: now, hour: hour, minute: minute)
            }
        }
        if !claimed.isEmpty { scheduleWrite() }
        return claimed
    }

    public func recordOutcome(id: UUID, _ outcome: ScheduledAgentTask.Outcome) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[idx].lastOutcome = outcome
        scheduleWrite()
    }

    /// DST-safe daily advance: always the next *future* wall-clock occurrence,
    /// never `+86400`.
    public nonisolated static func nextDailyFire(
        after date: Date, hour: Int, minute: Int, calendar: Calendar = .current
    ) -> Date {
        calendar.nextDate(
            after: date,
            matching: DateComponents(hour: hour, minute: minute),
            matchingPolicy: .nextTime
        ) ?? date.addingTimeInterval(86_400)
    }

    // MARK: - Disk I/O

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL)
            tasks = try JSONDecoder().decode([ScheduledAgentTask].self, from: data)
        } catch {
            print("[ScheduledTaskStore] load failed: \(error)")
        }
    }

    private func scheduleWrite() {
        let snapshot = tasks
        let url = storageURL
        let debounce = writeDebounce

        writeQueue.async { [weak self] in
            guard let self else { return }
            self.pendingWrite?.cancel()
            let item = DispatchWorkItem {
                do {
                    let data = try JSONEncoder().encode(snapshot)
                    try data.write(to: url, options: .atomic)
                } catch {
                    print("[ScheduledTaskStore] save failed: \(error)")
                }
            }
            self.pendingWrite = item
            self.writeQueue.asyncAfter(deadline: .now() + debounce, execute: item)
        }
    }
}
