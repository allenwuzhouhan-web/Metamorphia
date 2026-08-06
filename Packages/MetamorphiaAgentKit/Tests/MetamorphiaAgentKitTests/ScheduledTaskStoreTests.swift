import XCTest
@testable import MetamorphiaAgentKit

@MainActor
final class ScheduledTaskStoreTests: XCTestCase {

    private var tempURL: URL!

    override func setUp() {
        super.setUp()
        tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("scheduled-task-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("scheduled_tasks.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent())
        super.tearDown()
    }

    private func makeStore() -> ScheduledTaskStore {
        ScheduledTaskStore(storageURL: tempURL, writeDebounce: 0)
    }

    private func makeTask(
        title: String = "Check the thing",
        recurrence: ScheduledAgentTask.Recurrence = .once,
        nextFireAt: Date,
        origin: ScheduledAgentTask.Origin = .agent,
        routineKey: String? = nil
    ) -> ScheduledAgentTask {
        ScheduledAgentTask(
            title: title,
            prompt: "Check the thing and report.",
            recurrence: recurrence,
            nextFireAt: nextFireAt,
            origin: origin,
            routineKey: routineKey
        )
    }

    // MARK: - Persistence

    func testPersistenceRoundTrip() async throws {
        let store = makeStore()
        let task = makeTask(nextFireAt: Date().addingTimeInterval(3600))
        store.add(task)

        // Debounce is 0 but the write still hops queues; give it a beat.
        try await Task.sleep(nanoseconds: 300_000_000)

        let reloaded = ScheduledTaskStore(storageURL: tempURL, writeDebounce: 0)
        XCTAssertEqual(reloaded.tasks.count, 1)
        XCTAssertEqual(reloaded.tasks.first?.id, task.id)
        XCTAssertEqual(reloaded.tasks.first?.prompt, task.prompt)
    }

    // MARK: - claimDue: mark-before-run

    func testClaimDisablesOnceTaskBeforeAnyOutcomeIsRecorded() {
        let store = makeStore()
        let task = makeTask(nextFireAt: Date().addingTimeInterval(-60))
        store.add(task)

        let claimed = store.claimDue(now: Date(), limit: 5)

        XCTAssertEqual(claimed.map(\.id), [task.id])
        // Even though no outcome was ever recorded (simulated crash mid-run),
        // the task cannot fire again.
        XCTAssertTrue(store.claimDue(now: Date(), limit: 5).isEmpty)
        XCTAssertEqual(store.task(id: task.id)?.isEnabled, false)
    }

    func testClaimAdvancesDailyTaskPastNow() {
        let store = makeStore()
        let now = Date()
        let task = makeTask(
            recurrence: .daily(hour: 8, minute: 30),
            nextFireAt: now.addingTimeInterval(-120)
        )
        store.add(task)

        let claimed = store.claimDue(now: now, limit: 5)

        XCTAssertEqual(claimed.count, 1)
        let next = store.task(id: task.id)!.nextFireAt
        XCTAssertGreaterThan(next, now)
        let comps = Calendar.current.dateComponents([.hour, .minute], from: next)
        XCTAssertEqual(comps.hour, 8)
        XCTAssertEqual(comps.minute, 30)
        // Claiming again immediately finds nothing — no double fire.
        XCTAssertTrue(store.claimDue(now: now, limit: 5).isEmpty)
    }

    func testOverdueDailyTaskCoalescesToSingleCatchUpFire() {
        let store = makeStore()
        let now = Date()
        // Missed three days of fires while the lid was closed.
        let task = makeTask(
            recurrence: .daily(hour: 9, minute: 0),
            nextFireAt: now.addingTimeInterval(-3 * 86_400)
        )
        store.add(task)

        let claimed = store.claimDue(now: now, limit: 5)

        XCTAssertEqual(claimed.count, 1, "three missed fires must coalesce into one catch-up run")
        XCTAssertGreaterThan(store.task(id: task.id)!.nextFireAt, now)
    }

    func testClaimHonorsLimitAndLeavesRestDue() {
        let store = makeStore()
        let due = Date().addingTimeInterval(-60)
        let first = makeTask(title: "one", nextFireAt: due)
        let second = makeTask(title: "two", nextFireAt: due)
        store.add(first)
        store.add(second)

        XCTAssertEqual(store.claimDue(now: Date(), limit: 1).count, 1)
        XCTAssertEqual(store.claimDue(now: Date(), limit: 1).count, 1)
        XCTAssertTrue(store.claimDue(now: Date(), limit: 1).isEmpty)
    }

    func testFutureTasksAreNotClaimed() {
        let store = makeStore()
        store.add(makeTask(nextFireAt: Date().addingTimeInterval(600)))
        XCTAssertTrue(store.claimDue(now: Date(), limit: 5).isEmpty)
    }

    // MARK: - Daily advance (DST-safe wall clock)

    func testNextDailyFireCrossesDSTAtWallClockTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!

        // 2026-03-07 10:00 PST — the night before the spring-forward (Mar 8).
        var comps = DateComponents()
        comps.year = 2026; comps.month = 3; comps.day = 7; comps.hour = 10
        let beforeDST = calendar.date(from: comps)!

        let next = ScheduledTaskStore.nextDailyFire(
            after: beforeDST, hour: 8, minute: 30, calendar: calendar
        )

        let nextComps = calendar.dateComponents([.day, .hour, .minute], from: next)
        XCTAssertEqual(nextComps.day, 8)
        XCTAssertEqual(nextComps.hour, 8, "must land at wall-clock 8:30, not offset by the DST jump")
        XCTAssertEqual(nextComps.minute, 30)
        // Naive +86400 would give 23h across spring-forward; assert we didn't.
        XCTAssertNotEqual(next, beforeDST.addingTimeInterval(86_400))
    }

    // MARK: - Cancel semantics

    func testCancelDeletesAgentTaskButDisablesSystemRoutine() {
        let store = makeStore()
        let agentTask = makeTask(nextFireAt: Date().addingTimeInterval(60))
        let routine = makeTask(
            title: "Morning triage",
            recurrence: .daily(hour: 8, minute: 30),
            nextFireAt: Date().addingTimeInterval(60),
            origin: .system,
            routineKey: "morning.triage"
        )
        store.add(agentTask)
        store.add(routine)

        guard case .deleted = store.cancel(id: agentTask.id) else {
            return XCTFail("agent task should be deleted")
        }
        XCTAssertNil(store.task(id: agentTask.id))

        guard case .disabled = store.cancel(id: routine.id) else {
            return XCTFail("system routine should be disabled, not deleted")
        }
        XCTAssertEqual(store.task(id: routine.id)?.isEnabled, false)
    }

    // MARK: - Seeding

    func testSeedRoutineIsIdempotentEvenWhenDisabled() {
        let store = makeStore()
        let routine = makeTask(
            title: "Morning triage",
            recurrence: .daily(hour: 8, minute: 30),
            nextFireAt: Date().addingTimeInterval(60),
            origin: .system,
            routineKey: "morning.triage"
        )
        store.seedRoutineIfMissing(routine)
        store.seedRoutineIfMissing(routine)
        XCTAssertEqual(store.tasks.count, 1)

        // A cancelled (disabled) routine must NOT be resurrected by the seed.
        _ = store.cancel(id: routine.id)
        store.seedRoutineIfMissing(routine)
        XCTAssertEqual(store.tasks.count, 1)
        XCTAssertEqual(store.task(id: routine.id)?.isEnabled, false)
    }

    // MARK: - Reference resolution

    func testResolveByPrefixFullIdAndTitle() {
        let store = makeStore()
        let task = makeTask(title: "Wire check", nextFireAt: Date().addingTimeInterval(60))
        store.add(task)

        XCTAssertEqual(store.resolve(reference: String(task.id.uuidString.prefix(8)))?.id, task.id)
        XCTAssertEqual(store.resolve(reference: task.id.uuidString)?.id, task.id)
        XCTAssertEqual(store.resolve(reference: "wire check")?.id, task.id)
        XCTAssertNil(store.resolve(reference: "nonexistent"))
    }
}

// MARK: - Date parsing

final class AgentDateParsingTests: XCTestCase {
    func testAcceptedFormats() {
        XCTAssertNotNil(AgentDateParsing.parse("2026-08-16 09:00"))
        XCTAssertNotNil(AgentDateParsing.parse("2026-08-16T09:00"))
        XCTAssertNotNil(AgentDateParsing.parse("2026-08-16"))
    }

    func testRejectedInput() {
        XCTAssertNil(AgentDateParsing.parse("tomorrow morning"))
        XCTAssertNil(AgentDateParsing.parse("16/08/2026"))
        XCTAssertNil(AgentDateParsing.parse(""))
    }

    func testIncludesTime() {
        XCTAssertTrue(AgentDateParsing.includesTime("2026-08-16 09:00"))
        XCTAssertFalse(AgentDateParsing.includesTime("2026-08-16"))
    }
}

// MARK: - Delivery policy

final class BackgroundDeliveryPolicyTests: XCTestCase {
    func testUserRunInFlightAlwaysHolds() {
        XCTAssertEqual(
            BackgroundDeliveryPolicy.decide(
                dndActive: false, isUserRunInFlight: true,
                idleSeconds: 500, attentionScore: 0.1
            ),
            .hold
        )
    }

    func testDNDDeliversQuietly() {
        XCTAssertEqual(
            BackgroundDeliveryPolicy.decide(
                dndActive: true, isUserRunInFlight: false,
                idleSeconds: 500, attentionScore: 0.1
            ),
            .deliverQuiet
        )
    }

    func testDeepFlowDeliversQuietly() {
        XCTAssertEqual(
            BackgroundDeliveryPolicy.decide(
                dndActive: false, isUserRunInFlight: false,
                idleSeconds: 5, attentionScore: 0.9
            ),
            .deliverQuiet
        )
    }

    func testActiveButNotInFlowDeliversAll() {
        XCTAssertEqual(
            BackgroundDeliveryPolicy.decide(
                dndActive: false, isUserRunInFlight: false,
                idleSeconds: 5, attentionScore: 0.5
            ),
            .deliverAll
        )
    }

    func testIdleDeliversAll() {
        XCTAssertEqual(
            BackgroundDeliveryPolicy.decide(
                dndActive: false, isUserRunInFlight: false,
                idleSeconds: 400, attentionScore: 0.95
            ),
            .deliverAll
        )
    }
}

// MARK: - Registry sharing scope

final class ToolRegistrySharingScopeTests: XCTestCase {
    private struct EchoTool: ToolDefinition {
        let name: String
        let description = "Echo"
        let parameters: [String: Any] = [:]
        func execute(arguments: String) async throws -> String { "ran \(name)" }
    }

    private final class DenyAllGate: ToolSafetyGate, @unchecked Sendable {
        func register(toolName: String, tier: ToolRiskTier) {}
        func checkPermission(toolName: String, arguments: String) async -> ToolPermissionDecision {
            .deny(reason: "unattended test gate")
        }
    }

    func testLateRegistrationOnBaseIsVisibleThroughScope() async throws {
        let base = ToolRegistry(safetyGate: NullToolSafetyGate())
        let scope = ToolRegistry(sharing: base, safetyGate: NullToolSafetyGate())

        // Registered on the base AFTER the scope was created — the MCP case.
        base.register(EchoTool(name: "late_tool"), category: .productivity)

        XCTAssertTrue(scope.allToolNames().contains("late_tool"))
        let result = try await scope.execute(toolName: "late_tool", arguments: "{}")
        XCTAssertEqual(result, "ran late_tool")
    }

    func testScopeGateOverridesWhileBaseStaysPermissive() async throws {
        let base = ToolRegistry(safetyGate: NullToolSafetyGate())
        base.register(EchoTool(name: "gated_tool"), category: .productivity)
        let scope = ToolRegistry(sharing: base, safetyGate: DenyAllGate())

        let scoped = try await scope.execute(toolName: "gated_tool", arguments: "{}")
        XCTAssertTrue(scoped.hasPrefix("Error: Tool 'gated_tool' was blocked."), "got: \(scoped)")

        let direct = try await base.execute(toolName: "gated_tool", arguments: "{}")
        XCTAssertEqual(direct, "ran gated_tool")
    }

    func testRegistrationThroughScopeLandsOnBase() {
        let base = ToolRegistry(safetyGate: NullToolSafetyGate())
        let scope = ToolRegistry(sharing: base, safetyGate: NullToolSafetyGate())

        scope.register(EchoTool(name: "via_scope"), category: .productivity)

        XCTAssertTrue(base.allToolNames().contains("via_scope"))
    }
}
