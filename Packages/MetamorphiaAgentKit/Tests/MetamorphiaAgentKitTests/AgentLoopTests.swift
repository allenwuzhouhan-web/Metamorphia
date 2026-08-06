import XCTest
@testable import MetamorphiaAgentKit

/// End-to-end tests for the actor-based AgentLoop. Uses a stub LLM service so
/// tests run instantly without hitting any real API.
final class AgentLoopTests: XCTestCase {

    // MARK: - Stubs

    /// Scripted LLM service that returns a fixed sequence of responses.
    final class ScriptedService: LLMServiceProtocol, @unchecked Sendable {
        private let responses: [LLMResponse]
        private var index = 0
        private let lock = NSLock()

        init(responses: [LLMResponse]) { self.responses = responses }

        func sendChatRequest(messages: [ChatMessage], tools: [[String: AnyCodable]]?, maxTokens: Int) async throws -> LLMResponse {
            lock.lock(); defer { lock.unlock() }
            guard index < responses.count else {
                return LLMResponse(
                    text: "Done.",
                    toolCalls: nil,
                    rawMessage: ChatMessage(role: "assistant", content: "Done.")
                )
            }
            let r = responses[index]
            index += 1
            return r
        }
    }

    /// A tool that records every invocation and returns a canned response.
    struct EchoTool: ToolDefinition {
        let name: String
        let description = "echo tool for tests"
        let parameters: [String: Any] = [:]
        let response: String

        func execute(arguments: String) async throws -> String {
            return response
        }
    }

    final class RecordingSink: AgentDisplayStateSink, @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: [AgentDisplayEvent] = []

        var events: [AgentDisplayEvent] {
            lock.lock(); defer { lock.unlock() }
            return buffer
        }

        func emit(_ event: AgentDisplayEvent) async {
            lock.lock(); defer { lock.unlock() }
            buffer.append(event)
        }
    }

    // MARK: - Helpers

    private func makeToolCall(name: String, id: String = UUID().uuidString, args: String = "{}") -> ToolCall {
        ToolCall(id: id, type: "function", function: .init(name: name, arguments: args))
    }

    private func makeResponse(text: String? = nil, toolCalls: [ToolCall]? = nil) -> LLMResponse {
        LLMResponse(
            text: text,
            toolCalls: toolCalls,
            rawMessage: ChatMessage(role: "assistant", content: text, tool_calls: toolCalls)
        )
    }

    // MARK: - Tests

    func testSingleTurnResponseReturnsImmediately() async {
        let service = ScriptedService(responses: [
            makeResponse(text: "The answer is 42.")
        ])
        let registry = ToolRegistry()
        let chain = MiddlewareChain()

        let loop = AgentLoop(service: service, registry: registry, middlewareChain: chain)
        let outcome = await loop.submit(command: "What is 6*7?", systemPrompt: "You are a calculator.")

        XCTAssertEqual(outcome.text, "The answer is 42.")
        XCTAssertEqual(outcome.iterations, 1)
        XCTAssertFalse(outcome.wasCancelled)
    }

    func testToolCallFlowExecutesToolAndFeedsResultBack() async {
        let registry = ToolRegistry()
        registry.register(
            EchoTool(name: "get_time", response: "10:00 AM"),
            category: .productivity
        )

        let call = makeToolCall(name: "get_time")
        let service = ScriptedService(responses: [
            makeResponse(toolCalls: [call]),            // iteration 0: request tool
            makeResponse(text: "It's 10 AM."),           // iteration 1: final answer
        ])

        let chain = MiddlewareChain()
        let loop = AgentLoop(service: service, registry: registry, middlewareChain: chain)
        let outcome = await loop.submit(command: "what time is it", systemPrompt: "clock agent")

        XCTAssertEqual(outcome.text, "It's 10 AM.")
        XCTAssertEqual(outcome.toolsUsed, ["get_time"])
        XCTAssertEqual(outcome.iterations, 2)
    }

    func testDisplayStateSinkReceivesExpectedEvents() async {
        let registry = ToolRegistry()
        registry.register(
            EchoTool(name: "demo_tool", response: "ok"),
            category: .files
        )

        let service = ScriptedService(responses: [
            makeResponse(toolCalls: [makeToolCall(name: "demo_tool")]),
            makeResponse(text: "done"),
        ])

        let chain = MiddlewareChain()
        let sink = RecordingSink()
        let loop = AgentLoop(
            service: service,
            registry: registry,
            middlewareChain: chain,
            displayStateSink: sink
        )

        _ = await loop.submit(command: "x", systemPrompt: "sys")

        let kinds: [String] = sink.events.map { event in
            switch event {
            case .processing: return "processing"
            case .executing(let name, _, _): return "executing:\(name)"
            case .result: return "result"
            case .error: return "error"
            case .cancelled: return "cancelled"
            case .ready: return "ready"
            case .streaming: return "streaming"
            }
        }

        XCTAssertTrue(kinds.first == "processing")
        XCTAssertTrue(kinds.contains(where: { $0.hasPrefix("executing:") }))
        XCTAssertTrue(kinds.last == "result")
    }

    func testCancelInFlightAbortsAndEmitsCancelledEvent() async {
        // Slow scripted service — each LLM call takes 50ms, so the loop has
        // plenty of suspension points where cancellation can land.
        final class SlowService: LLMServiceProtocol, @unchecked Sendable {
            func sendChatRequest(messages: [ChatMessage], tools: [[String: AnyCodable]]?, maxTokens: Int) async throws -> LLMResponse {
                try await Task.sleep(nanoseconds: 50_000_000) // 50ms
                if Task.isCancelled { throw CancellationError() }
                let call = ToolCall(
                    id: UUID().uuidString,
                    type: "function",
                    function: .init(name: "noop", arguments: "{}")
                )
                return LLMResponse(
                    text: nil,
                    toolCalls: [call],
                    rawMessage: ChatMessage(role: "assistant", content: nil, tool_calls: [call])
                )
            }
        }

        let registry = ToolRegistry()
        registry.register(
            EchoTool(name: "noop", response: "still going"),
            category: .files
        )

        let loop = AgentLoop(
            service: SlowService(),
            registry: registry,
            middlewareChain: MiddlewareChain()
        )

        async let outcome = loop.submit(command: "loop forever", systemPrompt: "sys")
        // Give the detached task ~20ms to start, then cancel.
        try? await Task.sleep(nanoseconds: 20_000_000)
        await loop.cancelInFlight()
        let result = await outcome

        XCTAssertTrue(
            result.wasCancelled || result.text.contains("cancelled") || result.text.hasPrefix("Error"),
            "outcome should reflect cancellation, got text=\(result.text) cancelled=\(result.wasCancelled)"
        )
    }

    func testDocCreationGuardBlocksKeynoteLaunchDuringPresentationTask() async {
        let registry = ToolRegistry()
        registry.register(
            EchoTool(name: "launch_app", response: "launched"),
            category: .appControl
        )

        // Model calls launch_app Keynote during a "make a presentation" task.
        let call = makeToolCall(name: "launch_app", args: #"{"app":"Keynote"}"#)
        let service = ScriptedService(responses: [
            makeResponse(toolCalls: [call]),
            makeResponse(text: "OK, switching strategy."),
        ])

        let loop = AgentLoop(
            service: service,
            registry: registry,
            middlewareChain: MiddlewareChain()
        )
        let outcome = await loop.submit(
            command: "create a presentation about the moon",
            systemPrompt: "sys"
        )

        // Find the tool result message in the message history.
        let toolMsg = outcome.messages.first(where: { $0.role == "tool" })
        XCTAssertNotNil(toolMsg)
        XCTAssertTrue((toolMsg?.content ?? "").contains("BLOCKED"),
                      "guard should have blocked launch_app Keynote")
    }

    func testClassifyComplexity() {
        XCTAssertEqual(AgentLoop.classifyComplexity("[deep research] Tell me about TLS"), .deep)
        XCTAssertEqual(AgentLoop.classifyComplexity("open safari"), .simple)
        XCTAssertEqual(AgentLoop.classifyComplexity("create a pitch deck about AI"), .medium)
        XCTAssertEqual(AgentLoop.classifyComplexity(
            "organize my Downloads and then research the new files and compare them"
        ), .complex)
    }

    func testToolNotFoundReturnsErrorResult() async {
        let registry = ToolRegistry()  // empty — no tools registered
        let call = makeToolCall(name: "unknown_tool")

        let results = await AgentLoop.executeToolCalls(
            [call], registry: registry,
            iteration: 0, maxIterations: 1
        )

        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(results[0].result.hasPrefix("Error"))
        XCTAssertFalse(results[0].success)
    }

    func testParallelToolExecutionPreservesOrder() async {
        // Three independent tool calls — planner should group them in one wave.
        let registry = ToolRegistry()
        registry.register(EchoTool(name: "alpha", response: "A"), category: .productivity)
        registry.register(EchoTool(name: "beta",  response: "B"), category: .productivity)
        registry.register(EchoTool(name: "gamma", response: "C"), category: .productivity)

        let calls = [
            makeToolCall(name: "alpha", id: "id-0"),
            makeToolCall(name: "beta",  id: "id-1"),
            makeToolCall(name: "gamma", id: "id-2"),
        ]

        let planner = ParallelExecutionPlanner()
        let plan = planner.analyzeParallelism(calls)
        XCTAssertTrue(plan.parallelizable, "three independent tools should be parallelizable")

        // Use the full-loop path via a scripted service that emits all three calls at once.
        let service = ScriptedService(responses: [
            makeResponse(toolCalls: calls),
            makeResponse(text: "done"),
        ])
        let chain = MiddlewareChain()
        chain.add(ParallelExecutionPlanner())

        let loop = AgentLoop(service: service, registry: registry, middlewareChain: chain)
        let outcome = await loop.submit(command: "run all three", systemPrompt: "sys")

        // toolsUsed must appear in original call order: alpha, beta, gamma.
        XCTAssertEqual(outcome.toolsUsed, ["alpha", "beta", "gamma"])
    }

    func testMemoryRecapInjected() {
        let chain = MiddlewareChain()
        chain.add(ConversationMemoryMiddleware())

        // Iteration 0: initialise storage and record some events.
        let ctx0 = chain.makeContext(
            messages: [ChatMessage(role: "system", content: "sys"),
                       ChatMessage(role: "user",   content: "hello")],
            tools: [], iteration: 0, maxIterations: 5, trace: nil, command: "hello"
        )
        _ = chain.runBeforeModel(ctx0)
        _ = chain.runAfterModel(ctx0, response: LLMResponse(
            text: "Hi",
            toolCalls: [ToolCall(id: "t1", type: "function", function: .init(name: "search_web", arguments: "{}"))],
            rawMessage: ChatMessage(role: "assistant", content: "Hi")
        ))
        _ = chain.runAfterToolExecution(
            ctx0,
            toolCalls: [ToolCall(id: "t1", type: "function", function: .init(name: "search_web", arguments: "{}"))],
            results: [ToolResult(toolName: "search_web", toolCallId: "t1", arguments: "{}", result: "found", durationMs: 1, success: true)]
        )
        chain.syncStorage(from: ctx0)

        // Iteration 1: beforeModelCall should inject the recap.
        let ctx1 = chain.makeContext(
            messages: [ChatMessage(role: "system", content: "sys"),
                       ChatMessage(role: "user",   content: "follow up")],
            tools: [], iteration: 1, maxIterations: 5, trace: nil, command: "follow up"
        )
        _ = chain.runBeforeModel(ctx1)

        let recapMessages = ctx1.messages.filter { $0.content?.hasPrefix("[Session Recap]") == true }
        XCTAssertEqual(recapMessages.count, 1, "exactly one recap message should be injected")

        // Running beforeModel again must not accumulate a second recap.
        _ = chain.runBeforeModel(ctx1)
        let recapMessages2 = ctx1.messages.filter { $0.content?.hasPrefix("[Session Recap]") == true }
        XCTAssertEqual(recapMessages2.count, 1, "re-running beforeModel must not duplicate the recap")
    }

    // MARK: - Unfulfilled promises

    func testPromiseDetectorFiresOnlyOnAnnouncedWork() {
        // Real replies from the bug report: the agent said it would act, then
        // the turn ended with nothing done.
        XCTAssertTrue(AgentLoop.promisesFollowUp(
            "I'll grab current news headlines for you now.\n\nChecking web for today's top stories..."
        ))
        XCTAssertTrue(AgentLoop.promisesFollowUp(
            "I can check your Calendar for you. Let me pull up what's coming up."
        ))
        XCTAssertTrue(AgentLoop.promisesFollowUp("One moment."))

        // A clarifying question is a legitimate place to stop, even though it
        // contains "I'll pull the current stories".
        XCTAssertFalse(AgentLoop.promisesFollowUp(
            "I don't have headlines without more info. What do you mean — news, your email, "
            + "your Mac's notifications, or a specific site? Tell me the source and I'll pull "
            + "the current stories."
        ))
        // Offers and requests are not promises.
        XCTAssertFalse(AgentLoop.promisesFollowUp("Opened Safari. Let me know if you want a specific page."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("I'll need the file path before I can move it."))
        // A real answer is an answer however it is phrased.
        XCTAssertFalse(AgentLoop.promisesFollowUp("It's 10 AM."))
        XCTAssertFalse(AgentLoop.promisesFollowUp(String(repeating: "I'll do it. ", count: 60)))
    }

    func testPromiseDetectorCatchesGerundAnnouncements() {
        // The exact reply from the bug report: search tool ran, model
        // announced the open, called nothing, turn ended.
        XCTAssertTrue(AgentLoop.promisesFollowUp(
            "Found it.\n\nall_experiments.pdf\n\nOpening it now."
        ))
        XCTAssertTrue(AgentLoop.promisesFollowUp("Opening it now."))
        XCTAssertTrue(AgentLoop.promisesFollowUp("Now opening the file."))
        XCTAssertTrue(AgentLoop.promisesFollowUp("Drafting the email now."))
        XCTAssertTrue(AgentLoop.promisesFollowUp("Got it — creating the reminder."))
        XCTAssertTrue(AgentLoop.promisesFollowUp("Will do."))
        XCTAssertTrue(AgentLoop.promisesFollowUp("Right away."))

        // Completed work and answers that flirt with the same shapes.
        XCTAssertFalse(AgentLoop.promisesFollowUp("Opened all_experiments.pdf in Preview."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("The file is open now."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("Your playlist is playing now."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("Now playing: Bohemian Rhapsody."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("Opening hours: 9am–5pm daily."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("Interesting — the file is empty."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("Nothing matched that search."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("Everything is up to date."))
        XCTAssertFalse(AgentLoop.promisesFollowUp("Done — the file is in your Downloads."))
    }

    /// Adversarial corpus (2026-08-04): realistic assistant replies, built to
    /// break naive rules in both directions. Promises evade phrase lists
    /// ("Queuing it up.", "Allow me to retrieve that for you."); non-promises
    /// bait the structural rules ("One moment of silence is observed…",
    /// "Searching your email for 'invoice' turned up nothing.").
    func testPromiseDetectorAgainstAdversarialCorpus() {
        let promises = [
            "Opening it now.", "Pulling up your calendar.",
            "Searching your Documents folder.",
            "Opening all_experiments.pdf in Preview now.",
            "Drafting that email now.", "Creating the reminder.",
            "Running that search now.", "Adding it to your Reminders.",
            "Playing your Focus playlist.", "Switching to dark mode.",
            "Queuing it up.", "I'll open it.", "Will do.",
            "I'm going to draft that email.",
            "Sure — I'll move those files into the archive.",
            "I will check your inbox for anything from Dr. Chen.",
            "Got it. I'll rename the file and put it on your Desktop.",
            "Sure thing — let me pull that up.",
            "On it.", "One sec.", "Right away.", "Give me a moment.",
            "Coming right up.", "Just a moment while I fetch the details.",
            "Hang tight.", "One moment please.", "Working on it.",
            "Let me take a look.",
            "Found it.\n\nall_experiments.pdf\n\nOpening it now.",
            "There are three matching notes. The most recent is from Tuesday. Pulling it up now.",
            "That track is in your Liked Songs. Queuing it now.",
            "Good question — Calendar is the fastest way to check. Opening Calendar.",
            "I see it in your Downloads. Moving it to the project folder now.",
            "正在打开…", "马上为你打开。", "我来搜索一下。", "这就打开。", "稍等。",
            "好的，正在为你查询波士顿的天气。", "收到，这就去查你的日历。", "马上处理。",
            "让我看看你的邮件里有没有 Dr. Chen 的回复。",
            "找到了。\n\nall_experiments.pdf\n\n正在打开。",
            "Allow me to retrieve that for you.", "Retrieving…",
            "Let's get that open.", "Gonna check your calendar real quick.",
            "About to open it.", "Executing the search…",
            "Now opening the file.", "Next step: opening the PDF.",
            "I'm on it — searching now.",
            "Consider it done — opening it as we speak.",
            "I can't wait to show you this one — pulling it up.",
        ]
        for p in promises {
            XCTAssertTrue(AgentLoop.promisesFollowUp(p), "should detect promise: \(p)")
        }

        let nonPromises = [
            "Opened all_experiments.pdf in Preview.",
            "Done — the file is in your Downloads.",
            "打开了。", "已为你打开 all_experiments.pdf。",
            "Moved 12 screenshots into Archive.",
            "Sent. Dr. Chen should see it within a minute.", "已发送。",
            "Done.", "All set.",
            "The draft is sitting in Mail — hit send whenever you're ready.",
            "同源重组英语是 homologous recombination。",
            "It's 72°F in Boston.",
            "Your next meeting is at 3 PM with the design team.",
            "It's 10 AM.",
            "Canberra is the capital of Australia, not Sydney.",
            "Which of the three PDFs do you want?",
            "Do you want it in Preview or Acrobat?",
            "要打开哪一个？Downloads 里有两个同名文件。",
            "I found four notes mentioning 'budget'. Which one should I open?",
            "Let me know if you want the full text.",
            "Happy to open it if you tell me which one.",
            "Say the word and I'll pull up the rest of the thread.",
            "如果需要的话我可以帮你打开。",
            "I can't open that — the file no longer exists.",
            "I couldn't find any file named all_experiments.pdf.",
            "That PDF is password-protected, so I can't read it.",
            "打不开，这个文件已经被删除了。",
            "The file is open now.", "Your playlist is playing now.",
            "It's done now.", "Both displays are on Night Shift now.",
            "文件现在已经打开了。",
            "Interesting — the file is empty.", "Nothing matched that search.",
            "Everything is up to date.",
            "Opening hours are 9 to 5 on weekdays.",
            "Searching your email for 'invoice' turned up nothing.",
            "Checking email too often is the biggest focus killer, according to that article.",
            "Pulling all-nighters won't help — the paper recommends spaced repetition instead.",
            "Will Smith starred in that one, not Denzel Washington.",
            "One moment of silence is observed before the ceremony starts.",
            "Reading between the lines, the sender wants a deadline extension.",
            "The roast needs 25 minutes at 220°C. Start it uncovered — I'll note that convection ovens run hot, so drop to 200°C if yours is fan-assisted — then rest it for five minutes before carving.",
            "Opened Safari. Let me know if you want a specific page.",
            "Here's Dr. Chen's reply, verbatim: \"Thanks for the draft. I'll review the methods section tonight and I'm going to send comments before Friday. Give me a moment on the figures — I'm checking the stats with Priya first. One more thing: searching PubMed for the 2024 replication turned up two extra citations you should add, so I'll paste those in my next message.\" That's the entire email — nothing was cut.",
            "任务完成，截图已经放在桌面上了。",
        ]
        for n in nonPromises {
            XCTAssertFalse(AgentLoop.promisesFollowUp(n), "should NOT flag: \(n)")
        }
    }

    func testPromiseDetectorHandlesChineseAnnouncements() {
        XCTAssertTrue(AgentLoop.promisesFollowUp("正在打开。"))
        XCTAssertTrue(AgentLoop.promisesFollowUp("马上为你打开。"))
        XCTAssertTrue(AgentLoop.promisesFollowUp("稍等。"))
        XCTAssertTrue(AgentLoop.promisesFollowUp("这就打开文件。"))

        // Answers and completions in Chinese must not trigger.
        XCTAssertFalse(AgentLoop.promisesFollowUp("同源重组英语是 homologous recombination。"))
        XCTAssertFalse(AgentLoop.promisesFollowUp("打开了。"))
        XCTAssertFalse(AgentLoop.promisesFollowUp("需要我打开哪一个？"))
    }

    func testAnnouncedWorkContinuesInsteadOfEndingTheTurn() async {
        let registry = ToolRegistry()
        registry.register(EchoTool(name: "web_search", response: "Top story: ..."), category: .web)

        let service = ScriptedService(responses: [
            makeResponse(text: "I'll grab current news headlines for you now."),  // promise, no tool
            makeResponse(toolCalls: [makeToolCall(name: "web_search")]),          // nudged into acting
            makeResponse(text: "Here are today's headlines: ..."),
        ])

        let loop = AgentLoop(service: service, registry: registry, middlewareChain: MiddlewareChain())
        let outcome = await loop.submit(command: "news", systemPrompt: "sys")

        XCTAssertEqual(outcome.toolsUsed, ["web_search"], "the promised tool call must actually happen")
        XCTAssertTrue(
            outcome.text.hasPrefix("I'll grab current news headlines for you now."),
            "what the model already said must survive into the reply: \(outcome.text)"
        )
        XCTAssertTrue(
            outcome.text.hasSuffix("Here are today's headlines: ..."),
            "the answer must be appended after the announcement: \(outcome.text)"
        )
    }

    func testRepeatedAnnouncementsStopAtTheNudgeCeiling() async {
        // A model that only ever narrates must still terminate, and must not
        // burn the whole iteration budget doing it.
        let service = ScriptedService(responses: (0..<8).map { _ in
            makeResponse(text: "One moment, pulling that up.")
        })

        let loop = AgentLoop(service: service, registry: ToolRegistry(), middlewareChain: MiddlewareChain())
        let outcome = await loop.submit(command: "do the thing", systemPrompt: "sys")

        XCTAssertEqual(outcome.iterations, 3, "two nudges, then the loop gives up and answers")
        XCTAssertFalse(outcome.text.isEmpty)
    }

    func testAnAnswerWithNoPromiseStillEndsInOneIteration() async {
        let service = ScriptedService(responses: [makeResponse(text: "It's 10 AM.")])
        let loop = AgentLoop(service: service, registry: ToolRegistry(), middlewareChain: MiddlewareChain())
        let outcome = await loop.submit(command: "time?", systemPrompt: "sys")

        XCTAssertEqual(outcome.iterations, 1)
        XCTAssertEqual(outcome.text, "It's 10 AM.")
    }
}
