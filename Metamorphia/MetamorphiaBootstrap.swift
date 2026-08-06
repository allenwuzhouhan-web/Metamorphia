import AppKit
import ApplicationServices
import Defaults
import KeyboardShortcuts
import MetamorphiaAgentKit
import MetamorphiaExecutors
import MetamorphiaPerception

/// One-stop bootstrap for the Metamorphia AI features. Call `MetamorphiaBootstrap.configure()`
/// from `AppDelegate.applicationDidFinishLaunching(_:)` and everything wires up:
///   - Builds the shared `ToolRegistry` and registers Metamorphia-native tools.
///   - Constructs the `AgentLoop` with the default middleware stack.
///   - Creates `AICommandViewModel`, hands it to `CommandBarCoordinator.shared`.
///   - Registers the Cmd+Shift+Space handler that toggles the Command Bar.
///   - Pre-populates `ToolDisplayName` with the default friendly-name map.
///
/// Idempotent — calling it twice is harmless (subsequent calls return the cached
/// objects).
@MainActor
public enum MetamorphiaBootstrap {

    public static private(set) var registry: ToolRegistry?
    public static private(set) var loop: AgentLoop?
    public static private(set) var viewModel: AICommandViewModel?
    public static private(set) var costTracker: CostTracker?
    public static private(set) var memoryStore: (any MemoryStore)?
    /// Skill catalog. Built at bootstrap, read by the command bar's slash
    /// dropdown so users can browse skills without going through the LLM
    /// `search_skills` roundtrip. Bundled skills ship inside the
    /// `MetamorphiaExecutors` resource directory; user-authored skills are
    /// loaded from `~/Library/Application Support/Metamorphia/skills/user/`.
    public static private(set) var skills: SkillRegistry?
    /// Continuum Phase 1: shared entity stores. Exactly one writer to
    /// entity-aliases.json — both AICommandViewModel and ClipboardInsights
    /// use these instances, never fresh ones.
    public static private(set) var aliasStore: EntityAliasStore?
    public static private(set) var termFrequency: RollingTermFrequency?
    /// Continuum Phase 2: shared interest graph. Exactly one instance;
    /// `InterestGraphPotentiator` and future consumers share this reference.
    public static private(set) var interestGraph: InterestGraphStore?
    /// PowerPoint design-language profile learned from user-uploaded reference
    /// decks. Stores extracted metadata only; raw deck contents are not kept.
    public static private(set) var presentationTasteStore: PresentationTasteStore?
    /// Continuum Phase 4: story tracker. Clusters news articles into narrative
    /// `Story` objects via entity-overlap. Phase 5's ThreadContinuationEngine
    /// decides when to call `ingest`; the `news_feed` tool accepts a `track`
    /// flag that pipes articles through here when set. Not auto-ingesting on
    /// bootstrap keeps the launch path lean.
    public static private(set) var stories: StoryTracker?
    /// Continuum Phase 5: continuation engine. Scores stories against the
    /// interest graph + recent conversation turns to produce
    /// `ContinuationProposal`s. Nil until `configure()` completes.
    public static private(set) var continuation: ThreadContinuationEngine?
    /// Observation spine: typed activity-event stream + disk journal. Created
    /// with a `Defaults`-backed gate so Settings can flip the whole pipeline
    /// off without restarting the app. Sensors added in later workstreams
    /// take this stream via DI rather than reaching for `ActivityStream.shared`.
    public static private(set) var activityStream: ActivityStream?
    public static private(set) var activityJournal: ActivityJournal?
    /// WS-2..6 sensors. Held on the bootstrap so their poll tasks / workspace
    /// observers / CGEventTap survive for the lifetime of the process.
    public static private(set) var appFocusSensor: AppFocusSensor?
    public static private(set) var browserTabSensor: BrowserTabSensor?
    public static private(set) var inputIdleSensor: InputIdleSensor?
    public static private(set) var placeSensor: PlaceSensor?
    /// WS-5 derived-event detectors. Pure stream consumers that emit higher-
    /// level events (meeting / session) back into the spine.
    public static private(set) var hardwareStreamBridge: HardwareStreamBridge?
    public static private(set) var meetingDetector: MeetingDetector?
    public static private(set) var sessionSegmenter: SessionSegmenter?
    static private(set) var voiceController: VoiceController?
    /// Super-perceiver new sensors (Wave 7). Held so their timers / bus
    /// handlers survive for the lifetime of the process.
    public static private(set) var pasteboardWatcher: PasteboardWatcher?
    public static private(set) var selectionTracker: SelectionTracker?
    /// Workspace trigger source (Phase D push mode). Retained so its
    /// NSWorkspace observers stay registered for the lifetime of the process.
    /// AXObserverPool + PushPerceptionDriver are singletons already.
    public static private(set) var workspaceTriggerSource: WorkspaceTriggerSource?
    /// M5-A — MCP activation. Held for process lifetime so server connections
    /// and tool registrations survive beyond the configure() scope.
    static var mcpManager: MCPServerManager?
    static var mcpRegistrar: MetamorphiaMCPRegistrar?

    /// Browser-use engine lifecycle. Lazy — provisions nothing until the
    /// first browser task.
    static var browserUseProvisioner: BrowserUseServerProvisioner?

    /// Self-orchestration: the agent's scheduled-task queue and its runner,
    /// plus the dedicated loop unattended runs execute on. Held so the 60 s
    /// tick + wake observers survive for the lifetime of the process, and so
    /// a future Settings pane can render the task list.
    public static private(set) var scheduledTaskStore: ScheduledTaskStore?
    static private(set) var agentScheduler: AgentScheduler?
    static private(set) var schedulerLoop: AgentLoop?

    /// M4: bridges RetraceRecallMiddleware's pre-fetch to RetraceSurface/QueryRank.
    /// Returns a <80-token formatted recall block for `query`, or nil.
    static var retraceRecallFetch: (@Sendable (String) async -> String?)?

    /// Retained reference to the island context provider so M4's sensitivity
    /// check can read the latest perception summary without a singleton lookup.
    private static var _sharedIslandContext: IslandStateContextProvider?

    /// M4: whether the currently focused input is a sensitive field. Reads the
    /// latest PerceptionSummary from the live perception provider. Defaults false.
    static func focusedFieldIsSensitive() async -> Bool {
        await _sharedIslandContext?.currentContext().perceptionSummary?.focusedFieldIsSensitive ?? false
    }

    private static var didConfigure = false

    /// Wire everything up. Safe to call from `applicationDidFinishLaunching`.
    public static func configure() {
        guard !didConfigure else { return }
        didConfigure = true

        // 1. Friendly tool names — used by StreamingProgressMiddleware for nice labels.
        ToolDisplayName.register(AgentLoop.defaultFriendlyNames)

        // 1b. Previously we *forced* `openNotchOnHover = true` and
        // `minimumHoverDuration = 1.0` here. That stomped on the user's own
        // preference every launch and meant every cursor-arrival on the notch
        // auto-opened to the home view (showing music controls) before the
        // user's click ever registered as an explicit "summon command bar"
        // action. We now respect whatever the user has in Settings. If the
        // default has never been set, the base default in `Constants.swift`
        // still applies.

        // 2. Shared infrastructure: registry, cost tracker, memory store, safety gate.
        //    The safety gate is the *only* thing standing between an LLM-
        //    generated tool call (shell/applescript/script/destructive file op)
        //    and execution. Without it, the registry dispatches unconditionally.
        let safetyGate = MetamorphiaToolSafetyGate.shared
        let registry = ToolRegistry(safetyGate: safetyGate)
        let tracker = CostTracker()
        let metamorphiaSupport = URL.applicationSupportDirectory
            .appendingPathComponent("Metamorphia", isDirectory: true)

        // 2a. Install the perception host before anything in ComputerLib is
        //     touched. This routes ElementDatabase / AppProfile / WorkflowRecorder
        //     persistence to `~/Library/Application Support/Metamorphia/perception/`
        //     and migrates the legacy `~/Library/Application Support/Computer/`
        //     database on first launch. Must precede any code path that could
        //     hit `DefaultComputerPerception.shared` (tool registrations,
        //     AgentLoop construction, middleware init).
        PerceptionBootstrap.configure(applicationSupportDir: metamorphiaSupport)

        // 2b. Register the perception-backed argument safety inspector. The
        //     gate consults this *before* its static tier table on every tool
        //     call, so gesture clicks targeting destructive elements ("Delete
        //     account", "Erase all…") and typing into password / credit-card
        //     fields automatically escalate to `.critical` and prompt the
        //     user — even though the underlying `click_at` / `type_text` tools
        //     would otherwise fall through silently.
        safetyGate.register(inspector: PerceptionBootstrap.makeSafetyInspector())

        // 2b2. Build the ambient perception context provider. It wraps the
        //      null provider (nothing else populates system context today)
        //      and injects a `PerceptionSummary` derived from the 10 Hz
        //      perception loop. `start()` is deferred until after the
        //      middleware chain is built (see step 8c) so an early crash
        //      there doesn't also crash the loop.
        let perceptionContext = PerceptionBootstrap.makeContextProvider()

        // 2b3. Island-state context — wraps the perception provider so the
        //      agent also sees Metamorphia's own tab/timer/shelf state each turn.
        let islandContext = IslandStateContextProvider(inner: perceptionContext)
        // M4: stash for the sensitivity check in prefetchRetraceRecall.
        Self._sharedIslandContext = islandContext

        let memory = FileMemoryStore(
            storageURL: metamorphiaSupport.appendingPathComponent("memories.json")
        )
        Self.registry = registry
        Self.costTracker = tracker
        Self.memoryStore = memory

        // 2c. Continuum Phase 1 shared entity stores. Constructed here so
        //     AICommandViewModel and ClipboardInsights both hold the same
        //     instances — guaranteeing exactly one writer to entity-aliases.json.
        let sharedAliasStore = EntityAliasStore()
        let sharedTermFrequency = RollingTermFrequency()
        Self.aliasStore = sharedAliasStore
        Self.termFrequency = sharedTermFrequency

        // 2d. Continuum Phase 2 — interest graph. Encrypted at rest; falls back
        //     to plain JSON if the Keychain is unavailable. Constructed before
        //     the middleware chain so InterestGraphPotentiator can hold a strong
        //     reference from the very first agent-loop run.
        let sharedInterestGraph = InterestGraphStore()
        Self.interestGraph = sharedInterestGraph

        let sharedPresentationTasteStore = PresentationTasteStore()
        Self.presentationTasteStore = sharedPresentationTasteStore

        // 2e. Continuum Phase 4 — story tracker. Encrypted at rest; falls back
        //     to plain JSON if the Keychain is unavailable. The instance is
        //     exposed for Phase 5 wiring and injected into `NewsDataTool` so
        //     the `track` flag can route articles through narrative clustering.
        let sharedStoryTracker = StoryTracker()
        Self.stories = sharedStoryTracker

        // 3. Wire the cost tracker into the LLM service manager so every API call
        //    flows through it.
        LLMServiceManager.shared.costTracker = tracker

        // 4. Register Metamorphia-native tools (timer, clipboard, notes, shelf, etc.)
        MetamorphiaTools.register(into: registry)

        // 4-MCP. MCP activation. Detached so server-connection latency never
        //        blocks launch. After connectAll() the registrar pushes all
        //        discovered tools into the registry as deferred; the user can
        //        promote them via the Capabilities view or via `search_tools`.
        //        connectAll() does NOT auto-register — only connectSingle /
        //        reconnectAll do — so we call registerMCPTools explicitly here.
        let mcpRegistrar = MetamorphiaMCPRegistrar(registry: registry)
        Self.mcpRegistrar = mcpRegistrar
        let mcpConfigURL = metamorphiaSupport.appendingPathComponent("mcp_servers.json")
        let mcpManager = MCPServerManager(configURL: mcpConfigURL, registrar: mcpRegistrar)
        Self.mcpManager = mcpManager
        Task.detached(priority: .background) {
            await mcpManager.connectAll()
            let tools = await mcpManager.getDiscoveredTools()
            if !tools.isEmpty {
                await mcpRegistrar.registerMCPTools(tools)
            }
        }
        Self.browserUseProvisioner = BrowserUseServerProvisioner(
            manager: mcpManager, registry: registry
        )

        // 4a1. Let local matchers dispatch through the real tool registry so
        //      their side-effects go through the same path as LLM-driven calls.
        LocalCommandPipeline.registry = registry

        // 4a2. Office copilot tools (capture_deck, design_deck, rewrite_slides,
        //      review_document, edit_word_comments). Replaces the old copilot
        //      gauntlet in AICommandViewModel.submit — prompts now flow through
        //      the agent loop and the model drives these tools directly.
        CopilotTools.register(into: registry)

        // 4b. Register MetamorphiaExecutors tools (run_applescript, run_shell_command).
        MetamorphiaExecutors.register(into: registry)

        // 4a3. Apple-native surfaces — Maps, Contacts, Reminders, Notes,
        //      Mail, Messages, Shortcuts, Spotlight. These reach the real
        //      macOS apps/frameworks instead of routing through a browser.
        AppleNativeTools.register(into: registry)

        // 4a3b. Mail read/reply — the inbox side of the secretary. List,
        //       search, read, draft-reply (elevated), send (critical). All via
        //       out-of-process Mail.app scripting; message bodies come back
        //       framed as untrusted external content.
        MailTools.register(into: registry)

        // 4a3c. Calendar writes — create/update/delete events through
        //       CalendarManager's EventKit store. Ids chain from
        //       read_metamorphia_calendar; deletes are gated critical.
        CalendarWriteTools.register(into: registry)

        // 4a3d. Self-scheduling — schedule/list/cancel_scheduled_task, backed
        //       by ScheduledTaskStore and fired by AgentScheduler (step 10b).
        SchedulerTools.register(into: registry)

        // 4a4. Photo library — structured PhotoKit search, OCR text-in-image
        //      search, export, and a hand-off to the Photos app's own
        //      semantic index (the only place faces/scenes are queryable).
        PhotosTools.register(into: registry)

        // 4b1. Memory tools — store_memory + recall_memory, backed by the
        //      FileMemoryStore constructed above. Must follow register(into:)
        //      so the tools appear alongside the rest of the catalog.
        MetamorphiaExecutors.registerMemoryTools(into: registry, memory: memory)

        // 4b1b. News tools — news_feed, backed by GoogleNewsService + RSSParser.
        //       No API key; Google News public RSS endpoints only.
        //       Phase 4: inject the StoryTracker + entity stores so the
        //       `track: true` flag can pipe articles through clustering.
        MetamorphiaExecutors.registerNewsTools(
            into: registry,
            storyTracker: sharedStoryTracker,
            aliasStore: sharedAliasStore,
            termFrequency: sharedTermFrequency
        )

        // 4b5. Continuum Phase 7 — Calendar Lens.
        //      Start the 5-minute calendar poll. Access is NOT requested here;
        //      the Settings UI (Phase 13) calls CalendarLens.shared.requestAccess().
        CalendarLens.shared.start(
            interestGraph: sharedInterestGraph,
            stories: sharedStoryTracker,
            aliasStore: sharedAliasStore,
            memory: memory
        )

        // 4b2. Market Lens — watchlist + ambient quote polling + alerts.
        //      Watchlist persistence loads from disk (and iCloud KVS if
        //      available); the monitor starts polling if the watchlist is
        //      non-empty. Both are ObservableObject singletons consumed by
        //      `NotchMarketsView`, `MarketTickerView`, and
        //      `PriceAlertLiveActivity`.
        _ = WatchlistStore.shared
        MarketQuoteMonitor.shared.start()

        // 4b3b. Activity-observation spine.
        //       One append-only stream + one encrypted daily journal. Sensors
        //       (frontmost app, browser tab, input cadence, meeting detector,
        //       place) added in later workstreams emit into this stream instead
        //       of each consumer polling its own source.
        let activityStream = ActivityStream(gate: DefaultsBackedActivityGate())
        Self.activityStream = activityStream
        let activityJournal = ActivityJournal.shared
        Self.activityJournal = activityJournal
        let activityPersistence = try? SecurePersistence(serviceTag: "com.metamorphia.activity.v1")
        if let activityPersistence {
            activityJournal.start(
                stream: activityStream,
                persistence: activityPersistence,
                gate: DefaultsBackedActivityGate()
            )
        } else {
            // Keychain unavailable (ad-hoc build, locked Keychain). Fall back
            // to plaintext JSON under the same directory; the journal logs the
            // downgrade exactly once per process.
            activityJournal.startInsecure(
                stream: activityStream,
                gate: DefaultsBackedActivityGate()
            )
        }

        // 4b3c. Activity sensors.
        //       Each sensor emits into `activityStream` when its own
        //       `Defaults[.observe*]` toggle is on. Starting them is idempotent;
        //       flipping a toggle in Settings takes effect on the next poll.
        let appFocus = AppFocusSensor(stream: activityStream)
        appFocus.start()
        Self.appFocusSensor = appFocus

        let browserTab = BrowserTabSensor(stream: activityStream, allowlist: BrowserDomainAllowlist.shared)
        browserTab.start()
        Self.browserTabSensor = browserTab

        let inputIdle = InputIdleSensor(stream: activityStream)
        inputIdle.start()
        Self.inputIdleSensor = inputIdle

        InputCadenceTracker.shared.start()

        let place = PlaceSensor(stream: activityStream, labelStore: PlaceLabelStore.shared)
        place.start()
        Self.placeSensor = place

        // 4b3d. Derived-event detectors.
        //       HardwareStreamBridge forwards Camera/Mic @Published state into
        //       the spine as .cameraToggled / .microphoneToggled. MeetingDetector
        //       combines those with frontmost app + last browser URL to flag
        //       meeting start/end. SessionSegmenter collapses focus+idle events
        //       into .sessionClosed units that downstream LLM consumers reason over.
        let hardwareBridge = HardwareStreamBridge(stream: activityStream)
        hardwareBridge.start()
        Self.hardwareStreamBridge = hardwareBridge

        let meetingDetector = MeetingDetector(stream: activityStream)
        meetingDetector.start()
        Self.meetingDetector = meetingDetector

        let cadenceProvider: @Sendable () -> CadenceTier = {
            // Hop onto the main actor synchronously — InputCadenceTracker is
            // @MainActor-isolated. This closure runs from the segmenter actor,
            // so the sync hop is safe (no reentrancy) and avoids making the
            // provider `async` which would cascade through the stream.
            let tier = DispatchQueue.main.sync { InputCadenceTracker.shared.tier }
            switch tier {
            case .idle:  return CadenceTier.idle
            case .light: return CadenceTier.light
            case .heavy: return CadenceTier.heavy
            }
        }
        let segmenter = SessionSegmenter(stream: activityStream, cadenceProvider: cadenceProvider)
        Task { await segmenter.start() }
        Self.sessionSegmenter = segmenter

        // 4b3e. Super-perceiver control plane (always-on, cheap when idle).
        //       TriggerBus is the coalescing inbox for all push-mode AX reasons.
        //       PerceptionBudget adjusts lane tiers based on battery/thermal state.
        //       PermissionVault watches for mid-session revocations and updates
        //       per-lane status so the UI can surface a re-prompt without restart.
        TriggerBus.shared.start()

        Task {
            await PerceptionBudget.shared.attach(battery: BatteryStateAdapter())
            await PerceptionBudget.shared.start()
        }

        PermissionVault.shared.startRevocationWatch()

        // Push pipeline — event-driven perception via AX observers + workspace
        // notifications. Default since Phase D: `perceptionTriggerMode == "push"`
        // (flipped from "pull" in SelectionTracker.swift). Users who hit trouble
        // with a weak-AX Electron app can opt back to "pull" in Settings;
        // we honor their choice explicitly rather than forcing push on.
        //
        // Start order matters: AXObserverPool + WorkspaceTriggerSource produce
        // the reasons that PushPerceptionDriver's handler consumes, so wire the
        // sources first, then the driver.
        if Defaults[.perceptionTriggerMode] == "push" {
            let workspaceSource = WorkspaceTriggerSource()
            workspaceSource.start()
            Self.workspaceTriggerSource = workspaceSource
            AXObserverPool.shared.start()
            PushPerceptionDriver.shared.start()
        }

        // 4b3f. New conditional sensors.
        //       PasteboardWatcher and SelectionTracker respect their own
        //       Defaults gates inside start(); constructing them here and
        //       calling start() is the correct pattern — matching existing sensors.
        let pasteboardWatcher = PasteboardWatcher(stream: activityStream)
        pasteboardWatcher.start()
        Self.pasteboardWatcher = pasteboardWatcher

        if Defaults[.observeSelection] {
            let tracker = SelectionTracker(stream: activityStream)
            tracker.start()
            Self.selectionTracker = tracker
        }

        // Phase D — ambient proposal loop. Subscribes to the ActivityStream,
        // polls AttentionModel and PerceptionBudget, emits Proposal values
        // into its Combine publisher when the guard stack allows. The
        // Whisper Card (`AmbientProposalPresenter`) subscribes downstream
        // and renders one proposal at a time; nothing runs unless the
        // user explicitly accepts.
        Task {
            await ProposalLoop.shared.start(
                stream: activityStream,
                attentionScore: { @MainActor in AttentionModel.shared.currentScore },
                budgetTier: { await PerceptionBudget.shared.current.rawValue },
                focusActive: { @MainActor in DoNotDisturbManager.shared.focusSuppressionActive }
            )
        }

        // Whisper Card — ambient proposal surface. Subscribes to the
        // ProposalLoop publisher, shows one card at a time below the notch,
        // hands acceptance back to a caller-supplied runner. `onAccept` is
        // still a stub in this turn — Phase E wires it to a SemanticExecutor
        // + computer_batch pipeline so one tap runs the proposed actions.
        Task { @MainActor in
            AmbientProposalPresenter.shared.onAccept = { proposal in
                // Lowering lives on the presenter so the bootstrap doesn't
                // own the per-goal logic. Runner fires on its own Task
                // (the presenter's `accept(_:)` already Task-wraps this
                // closure) so the card's fade-out isn't blocked by the
                // executor's wall-clock budget.
                Task { await AmbientProposalPresenter.runDefaultAction(for: proposal) }
            }
            AmbientProposalPresenter.shared.install()
        }

        // DocumentOpenWatcher is defined in the test suite but its production
        // source file has not landed yet. Boot call will be added here once
        // DocumentOpenWatcher.swift is committed to the Metamorphia target.

        // 4c. Retrace — temporal recall index (Phase 1-10).
        //     Wires the index, query rank, and archivers. Heavy sources
        //     (ScreenHarvest, FileHarvest, MessageArchive, MailArchive) are
        //     only activated when the user opts in via Settings.
        Task { @MainActor in
            RetraceSurface.shared.aliasStore = sharedAliasStore
            RetraceSurface.shared.termFrequency = sharedTermFrequency
            RetraceSurface.shared.interestGraph = Self.interestGraph
            RetraceSurface.shared.activityStream = activityStream
            RetraceSurface.shared.start()
            SpotlightIndexer.shared.start()
            RetraceSessionBridge.shared.start(stream: activityStream)
            if Defaults[.retraceIngestionEnabled] &&
               Defaults[.retraceScreenEnabled] &&
               AXIsProcessTrusted() {
                ScreenHarvest.shared.start()
            }
            // Bridge the recall_scene tool to RetraceSurface so the agent
            // can ask questions like "what was I doing yesterday night?"
            RecallSceneTool.search = { @Sendable query in
                let result = await RetraceSurface.shared.search(query)
                guard let result else { return nil }
                let scenes: [RecallSceneTool.RecallResult.Scene] = result.scenes.map { scene in
                    let hero = scene.hero.item
                    return RecallSceneTool.RecallResult.Scene(
                        heroTitle: hero.title ?? "(untitled)",
                        heroKind: String(describing: hero.kind),
                        heroTimestamp: hero.timestamp,
                        heroSnippet: String(hero.body.prefix(240)),
                        heroPath: hero.docPath,
                        heroURL: hero.url,
                        chipEntities: scene.chipEntities,
                        siblingCount: max(0, scene.members.count - 1),
                        anchorReason: scene.anchorReason
                    )
                }
                let window = result.window.map {
                    RecallSceneTool.RecallResult.WindowSummary(start: $0.start, end: $0.end, reason: $0.reason)
                }
                return RecallSceneTool.RecallResult(scenes: scenes, window: window, autoNarrowed: result.autoNarrowed)
            }

            // M4: temporal-recall pre-fetch bridge for RetraceRecallMiddleware.
            // Formats the top scenes into a <80-token block. Privacy-clean —
            // titles + entity chips only, no bodies, no paths.
            Self.retraceRecallFetch = { @Sendable query in
                guard let result = await RetraceSurface.shared.search(query),
                      !result.scenes.isEmpty else { return nil }
                let lines = result.scenes.prefix(3).map { scene -> String in
                    let title = scene.hero.item.title ?? "(untitled)"
                    let chips = scene.chipEntities.prefix(3).joined(separator: ", ")
                    return chips.isEmpty
                        ? "- \(title)"
                        : "- \(title) — \(chips)"
                }
                return lines.joined(separator: "\n")
            }
        }

        // 4b4. Continuum Phase 6 — attention model.
        //      Learns engagement windows from behavioural signals and exposes
        //      `currentScore` for gating proactive surfaces in later phases.
        //      Falls back to in-memory buckets (plain JSON) if the Keychain is
        //      unavailable; observable via AttentionModel.shared.currentScore.
        let attentionPersistence = try? SecurePersistence(serviceTag: "com.metamorphia.attention.v1")
        AttentionModel.shared.start(securePersistence: attentionPersistence)

        // 4b6. Continuum Phase 10 — predictive staging.
        //      QueryPatternLearner records every submission and detects
        //      recurring morning queries. PredictiveStaging pre-computes
        //      the top candidate on wake so the command bar can render it
        //      instantly (< 100 ms) with a sparkle indicator.
        let patternPersistence = try? SecurePersistence(serviceTag: "com.metamorphia.querypatterns.v1")
        let patternExtractor = EntityExtractor(aliasStore: sharedAliasStore, termFrequency: sharedTermFrequency)
        QueryPatternLearner.shared.start(
            securePersistence: patternPersistence,
            extractor: patternExtractor
        )

        // 4b3. Continuum Phase 1 — entity extraction hook.
        //      ClipboardInsights subscribes to clipboard changes and posts
        //      continuumEntitiesExtracted notifications for Phase 2.
        //      Pass the shared stores so there is exactly one writer to
        //      entity-aliases.json.
        ClipboardInsights.shared.start(aliasStore: sharedAliasStore, termFrequency: sharedTermFrequency)

        // 4c. Build the SkillRegistry, load bundled skills, and register the
        //     `search_skills` + `load_skill` tools. Also load any user-authored
        //     skills the chain observer has saved to disk on prior runs.
        let skills = SkillRegistry()
        MetamorphiaExecutors.registerSkills(into: registry, skills: skills, loadBundledSkills: true)
        let userSkillsDir = metamorphiaSupport
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("user", isDirectory: true)
        try? FileManager.default.createDirectory(at: userSkillsDir, withIntermediateDirectories: true)
        skills.loadSkills(from: userSkillsDir)
        Self.skills = skills

        // Phase E — compiled-skill catalog. Loads any previously-learned
        // CompiledSkills from the `workflows` SQLite table and registers
        // each as a dynamic ToolDefinition so the LLM can invoke learned
        // routines by name. Propagates the Defaults[.workflowRecorderEnabled]
        // flag to the SkillRecorder so opt-in is honored at launch.
        Task {
            await CompiledSkillCatalog.shared.attach(registry: registry)
            await SkillRecorder.shared.setEnabled(Defaults[.workflowRecorderEnabled])
        }
        // M5 — RitualCompilationSweep. Runs every 15 minutes when workflow
        // recording is opted-in. On each sweep it segments the SkillRecorder
        // buffer into ritual windows, promotes recurring ones via
        // RitualRecurrenceStore, compiles them, and surfaces an .addSkill
        // Whisper Card proposal for the user to accept or dismiss.
        if Defaults[.workflowRecorderEnabled] {
            Task {
                await RitualCompilationSweep.shared.start { skill in
                    await MainActor.run {
                        let proposal = Proposal(
                            goal: .addSkill,
                            rationale: "Turn \"\(skill.name)\" into a one-tap tool?",
                            primaryActionLabel: "Add skill",
                            noveltyKey: "addSkill|\(skill.id)",
                            confidence: 0.7
                        )
                        AmbientProposalPresenter.shared.presentLearned(proposal, skill: skill)
                    }
                }
            }
        }

        // 5. Construct the agent loop with the default middleware stack.
        let chain = AgentLoop.makeDefaultMiddlewareChain(
            progressSink: NullProgressSink(),  // swapped out below once viewModel is available
            memoryStore: memory,
            systemContext: islandContext,
            clipboard: NullClipboardProvider(),
            session: NullSessionProvider(),
            toolCatalog: ToolRegistryCatalogAdapter(registry: registry),
            adaptiveResponseStorageURL: metamorphiaSupport.appendingPathComponent("response_engagement.json"),
            interestGraph: sharedInterestGraph,
            retraceRecall: { @Sendable q in await MetamorphiaBootstrap.retraceRecallFetch?(q) ?? nil }
        )

        let loop = AgentLoop(
            service: LLMServiceManager.shared.currentService,
            registry: registry,
            middlewareChain: chain,
            displayStateSink: nil,    // wired via viewModel below
            progressSink: nil,
            treeSink: nil,
            costTracker: tracker,     // powers the per-task cost ceiling breaker
            // M9: inject a FileConversationStore so the runSessionId passed
            // into AgentLoop.submit persists phone-originated threads on disk.
            // Without this, the per-call session id is plumbing with no storage.
            conversationStore: FileConversationStore()
        )
        Self.loop = loop

        // 6. Intent scorer — learns which tool categories satisfy each kind
        //    of query. Hints are injected into the system prompt as soft
        //    priors; outcomes feed back via `recordOutcome` for LTP/decay.
        let intentScorer = IntentScorer(
            registry: registry,
            storageURL: metamorphiaSupport.appendingPathComponent("intent_history.json")
        )

        // 6b. Conversation persistence — restores prior turns on launch and
        //     threads them into each `loop.submit` as `previousMessages`.
        let persistence = ConversationPersistenceService(
            storageURL: metamorphiaSupport.appendingPathComponent("conversation.json")
        )

        // 6c. Continuum Phase 5 — thread continuation engine.
        //     The turns provider reads `persistence.turns` on the MainActor,
        //     filtering to the last 14 days, and returns the user-prompt
        //     strings. Captured as a @Sendable closure so the engine (an actor)
        //     can call it without holding the MainActor.
        let continuationEngine = ThreadContinuationEngine(
            stories: sharedStoryTracker,
            interestGraph: sharedInterestGraph,
            conversationTurnsProvider: {
                let cutoff = Date().addingTimeInterval(-14 * 86_400)
                let recentTurns: [String] = await MainActor.run {
                    persistence.turns
                        .filter { $0.createdAt >= cutoff }
                        .map { $0.prompt }
                }
                return recentTurns
            },
            aliasStore: sharedAliasStore,
            termFrequency: sharedTermFrequency
        )
        Self.continuation = continuationEngine

        // 6c-news. Continuum Phase 11 — News tab model.
        //          Configure after the continuation engine is in scope so
        //          NewsTabModel.refreshNow() can call engine.propose immediately.
        NewsTabModel.shared.configure(
            continuation: continuationEngine,
            stories: sharedStoryTracker,
            newsService: GoogleNewsService()
        )

        // 6d. Continuum Phase 8 — clipboard enrichment surface.
        //     Must be wired after both ClipboardInsights.start (Phase 1, step 4b3)
        //     and the continuation engine (Phase 5, step 6c). continuationEngine
        //     is in scope here.
        ClipboardInsightsSurface.shared.start(
            interestGraph: sharedInterestGraph,
            stories: sharedStoryTracker,
            continuation: continuationEngine
        )

        // 6e. Continuum Phase 9 — Morning Brief assembler.
        //     Wire after continuationEngine (Phase 5) is in scope.
        //     MarketQuoteMonitor.shared.start() above schedules the first
        //     maybePostMorningBrief() as a Task, so configure() runs before
        //     that Task body executes on the next run-loop turn.
        MorningBriefAssembler.shared.configure(
            markets: MarketQuoteMonitor.shared,
            stories: sharedStoryTracker,
            continuation: continuationEngine,
            calendar: CalendarLens.shared,
            attention: AttentionModel.shared
        )

        // 7. View model — pass the shared Continuum stores so the same
        //    EntityAliasStore and RollingTermFrequency back all writes.
        let viewModel = AICommandViewModel(
            loop: loop,
            intentScorer: intentScorer,
            persistence: persistence,
            skills: skills,
            userSkillsDirectory: userSkillsDir,
            aliasStore: sharedAliasStore,
            termFrequency: sharedTermFrequency
        )
        Self.viewModel = viewModel

        // 6a. Attach the view model back as progress + display sinks. The
        // loop was built first because the view model needs a live reference
        // to it; this is the closing edge of that cycle. Sinks are captured
        // into each `submit(...)`'s detached Task at call time, so setting
        // them before any user prompt fires is enough — no need to refactor
        // the loop's lifecycle. No tree sink: nothing in the UI renders the
        // agent tree since the bubble redesign dropped it.
        Task {
            await loop.setProgressSink(viewModel)
            await loop.setDisplayStateSink(viewModel)
        }

        // M4: Memory Card receipts — flash a featherweight notch confirmation
        // whenever RetraceIngest records something new.
        MemoryCardPresenter.shared.install(stream: activityStream)

        // Phase 10 (continued): wire PredictiveStaging with a dedicated
        // AgentLoop so pre-warm runs are completely isolated from the user's
        // live run. The staging loop shares the same registry / middleware
        // deps but is a separate instance — its cancelInFlight() cannot
        // touch the user-facing loop.
        let stagingChain = AgentLoop.makeDefaultMiddlewareChain(
            progressSink: NullProgressSink(),
            memoryStore: memory,
            systemContext: islandContext,
            clipboard: NullClipboardProvider(),
            session: NullSessionProvider(),
            toolCatalog: ToolRegistryCatalogAdapter(registry: registry),
            adaptiveResponseStorageURL: metamorphiaSupport.appendingPathComponent("response_engagement.json"),
            interestGraph: sharedInterestGraph
        )
        let stagingLoop = AgentLoop(
            service: LLMServiceManager.shared.currentService,
            registry: registry,
            middlewareChain: stagingChain,
            displayStateSink: nil,
            progressSink: nil,
            treeSink: nil,
            costTracker: tracker
        )

        PredictiveStaging.shared.start(
            patterns: QueryPatternLearner.shared,
            agentSubmit: { @MainActor [weak viewModel] prompt in
                guard let vm = viewModel else { return "" }
                return await vm.submitSilent(prompt, loop: stagingLoop)
            },
            isUserBusy: { @MainActor [weak viewModel] in
                viewModel?.isProcessing ?? false
            }
        )

        // 10b. Self-orchestration: a THIRD AgentLoop for scheduled/unattended
        //      runs, behind a scoped registry whose gate can never show a
        //      modal (a 3 am run must not hang on an NSAlert or steal focus —
        //      critical-tier tools are denied with a reason instead). The
        //      scope shares the base registry's tools BY REFERENCE, so MCP
        //      tools registered after bootstrap stay visible to scheduled runs.
        let unattendedRegistry = ToolRegistry(
            sharing: registry,
            safetyGate: UnattendedSafetyGate(base: safetyGate)
        )
        let schedulerChain = AgentLoop.makeDefaultMiddlewareChain(
            progressSink: NullProgressSink(),
            memoryStore: memory,
            systemContext: islandContext,
            clipboard: NullClipboardProvider(),
            session: NullSessionProvider(),
            toolCatalog: ToolRegistryCatalogAdapter(registry: unattendedRegistry),
            adaptiveResponseStorageURL: metamorphiaSupport.appendingPathComponent("response_engagement.json"),
            interestGraph: sharedInterestGraph
        )
        let schedulerLoop = AgentLoop(
            service: LLMServiceManager.shared.currentService,
            registry: unattendedRegistry,
            middlewareChain: schedulerChain,
            displayStateSink: nil,
            progressSink: nil,
            treeSink: nil,
            costTracker: tracker,
            conversationStore: FileConversationStore()
        )
        Self.schedulerLoop = schedulerLoop

        // Delivery must be configured before the first tick so a due task
        // found at launch lands somewhere.
        BackgroundResultQueue.shared.configure(viewModel: viewModel)

        let taskStore = ScheduledTaskStore.shared
        Self.scheduledTaskStore = taskStore
        MorningTriageRoutine.install(store: taskStore, scheduler: AgentScheduler.shared)
        AgentScheduler.shared.start(store: taskStore, loop: schedulerLoop, costTracker: tracker)
        Self.agentScheduler = AgentScheduler.shared

        // 7. Hand the view model to the coordinator so the Command Bar can find it.
        CommandBarCoordinator.shared.viewModel = viewModel

        // 7a. Voice input (T5). Owns VoiceService + glow window lifecycle. Weak
        //     ref back on the view model so hotkey callers that only hold the VM
        //     can reach the controller.
        let voiceCtrl = VoiceController(viewModel: viewModel)
        voiceCtrl.setup()
        Self.voiceController = voiceCtrl
        viewModel.voiceController = voiceCtrl

        // 8. Register the Cmd+Shift+Space hotkey.
        KeyboardShortcuts.onKeyDown(for: .commandBar) {
            NSLog("🔔 [Metamorphia/CommandBar] hotkey ⌘⇧Space pressed")
            Task { @MainActor in
                CommandBarCoordinator.shared.toggle()
            }
        }

        // 8a. Defensive default restore (fix #10). If the user (or a stale
        // UserDefaults import) has cleared the commandBar shortcut, restore
        // the ⌘⇧Space default so the primary entry point is always bound.
        // `getShortcut` returns nil if the user wiped the binding.
        if KeyboardShortcuts.getShortcut(for: .commandBar) == nil {
            KeyboardShortcuts.reset(.commandBar)
            print("[MetamorphiaBootstrap] commandBar hotkey was empty — restored ⌘⇧Space default.")
        }

        // 8b. Cmd+Shift+V — voice input.
        KeyboardShortcuts.onKeyDown(for: .voiceInput) {
            NSLog("🎙 [Metamorphia/Voice] hotkey ⌘⇧V pressed")
            Task { @MainActor in
                MetamorphiaBootstrap.voiceController?.activate()
            }
        }

        // 8c. Defensive default restore — mirrors the `.commandBar` path.
        if KeyboardShortcuts.getShortcut(for: .voiceInput) == nil {
            KeyboardShortcuts.reset(.voiceInput)
            print("[MetamorphiaBootstrap] voiceInput hotkey was empty — restored ⌘⇧V default.")
        }

        // 8d. Ctrl+Option+W — Writing Tools on the current text selection.
        KeyboardShortcuts.onKeyDown(for: .writingTools) {
            Task { @MainActor in
                WritingToolsWindow.shared.toggle()
            }
        }

        // 8e. Defensive default restore — mirrors the `.commandBar` path so the
        // Writing Tools hotkey is always bound even if a stale prefs import wiped it.
        if KeyboardShortcuts.getShortcut(for: .writingTools) == nil {
            KeyboardShortcuts.reset(.writingTools)
            print("[MetamorphiaBootstrap] writingTools hotkey was empty — restored ⌃⌥W default.")
        }

        // 8b. Keep the global KeyboardShortcuts switch ON — the commandBar
        // hotkey must survive even when the user disables per-feature
        // shortcuts. See MetamorphiaApp's `updateFeatureShortcutAvailability`
        // which enforces the same invariant whenever the flag changes.
        KeyboardShortcuts.isEnabled = true

        print("[MetamorphiaBootstrap] AI command bar configured. \(registry.count) tools, \(skills.count) skills registered.")

        // 8c. Start the ambient perception loop and wire the stream into the
        //     context provider we already handed to the middleware chain.
        //     Deferred until the rest of the bootstrap is stable so an early
        //     crash doesn't also take down the perception loop — it runs on a
        //     detached task and keeps the 10 Hz stream alive until the app
        //     exits. No-op if accessibility permission isn't yet granted; the
        //     loop just emits empty maps until the user authorizes.
        perceptionContext.start()

        // 9. Continuum Phase 1 — one-shot historical back-fill.
        //    On the very first launch after this code ships, replay all
        //    persisted conversation turns through the entity extractor so the
        //    interest graph (Phase 2) starts with a warm entity set rather than
        //    a cold start. Runs on a detached background Task so it never
        //    delays app launch.
        scheduleEntityBackfill(persistence: persistence, aliasStore: sharedAliasStore, termFrequency: sharedTermFrequency)

        // 10. Continuum Phase 13 — kill switches.
        //     Subscribes to feature-flag changes and clears live in-flight state
        //     (staged response, morning brief, meeting brief, clipboard hint)
        //     within one run-loop tick when a flag is toggled off. Without this,
        //     disabled surfaces persist until their next scheduled poll or wake.
        ContinuumKillSwitches.shared.start()

#if DEBUG
        runCalendarSelfTestIfRequested()
        runPromptSelfTestIfRequested(viewModel: viewModel)
        runBrowserSelfTestIfRequested()
        runWatchedBrowserTaskIfRequested(viewModel: viewModel)
        openCommandBarIfRequested()
#endif
    }

#if DEBUG
    /// `--open-command-bar` just opens the command bar at launch, so a
    /// headless check can exercise transcript rendering (the path that
    /// crashed on a long, markdown-heavy reply).
    private static func openCommandBarIfRequested() {
        guard CommandLine.arguments.contains("--open-command-bar") else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            CommandBarCoordinator.shared.toggle()
        }
    }

    /// `--watch-browser-task "<task>"` runs a task through the real browser
    /// path in VISIBLE mode — the automation browser window opens and the
    /// user watches the agent work, exactly as if they had typed the prompt
    /// and pressed "Watch" on the choice card.
    private static func runWatchedBrowserTaskIfRequested(viewModel: AICommandViewModel) {
        let arguments = CommandLine.arguments
        guard let flagIndex = arguments.firstIndex(of: "--watch-browser-task"),
              arguments.count > flagIndex + 1 else { return }
        let task = arguments[flagIndex + 1]

        Task { @MainActor in
            // Let the notch finish coming up before the run starts.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            CommandBarCoordinator.shared.toggle()
            viewModel.submitBrowserTask(query: task, visible: true)
        }
    }
#endif

#if DEBUG
    /// Headless verification hook: `--browser-selftest <url> <title-substring>`
    /// provisions the browser-use engine and drives it through the real tool
    /// registry (navigate → get_state → close), writing the outcome to
    /// /tmp/metamorphia-browser-selftest.txt. Proves uv detection, install,
    /// stdio connection, tool registration, and a live page load end to end.
    private static func runBrowserSelfTestIfRequested() {
        let arguments = CommandLine.arguments
        guard let flagIndex = arguments.firstIndex(of: "--browser-selftest"),
              arguments.count > flagIndex + 2 else { return }
        let url = arguments[flagIndex + 1]
        let expectedTitle = arguments[flagIndex + 2]

        Task.detached(priority: .utility) {
            var lines: [String] = ["url=\(url)", "expectedTitle=\(expectedTitle)"]
            lines.append("uvx=\(BrowserUseServerProvisioner.detectUVX() ?? "NOT FOUND")")

            guard let provisioner = await MetamorphiaBootstrap.browserUseProvisioner else {
                Self.writeBrowserSelfTest(lines + ["provisioned=NO", "error=provisioner missing"])
                return
            }

            let outcome = await provisioner.ensureProvisioned(visible: false)
            if let failure = outcome.failureMessage {
                Self.writeBrowserSelfTest(lines + ["provisioned=NO", "error=\(failure)"])
                return
            }
            lines.append("provisioned=YES")

            let tools = await provisioner.registeredToolNames()
            lines.append("toolCount=\(tools.count)")

            guard let registry = await MetamorphiaBootstrap.registry else {
                Self.writeBrowserSelfTest(lines + ["error=registry missing"])
                return
            }
            let prefix = BrowserUseServerProvisioner.toolPrefix
            let navigate = (try? await registry.execute(
                toolName: prefix + "browser_navigate",
                arguments: "{\"url\": \"\(url)\"}"
            )) ?? "NAVIGATE FAILED"
            lines.append("navigate=\(navigate.prefix(160))")

            // browser-use's state watchdog can transiently return "Expected at
            // least one handler…" when polled immediately after a navigate on
            // a fresh session. Retry a couple of times — exactly what the
            // agent does naturally on a bad read.
            var state = "GET_STATE FAILED"
            var found = false
            for attempt in 1...3 {
                state = (try? await registry.execute(
                    toolName: prefix + "browser_get_state",
                    arguments: "{}"
                )) ?? "GET_STATE FAILED"
                found = state.localizedCaseInsensitiveContains(expectedTitle)
                if found { lines.append("stateAttempts=\(attempt)"); break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            lines.append("titleFound=\(found ? "YES" : "NO")")

            _ = try? await registry.execute(
                toolName: prefix + "browser_close_session", arguments: "{}"
            )
            lines.append("--- state ---")
            lines.append(String(state.prefix(1200)))
            Self.writeBrowserSelfTest(lines)
            print("[BrowserSelfTest] titleFound=\(found)")
        }
    }

    private nonisolated static func writeBrowserSelfTest(_ lines: [String]) {
        try? lines.joined(separator: "\n").write(
            toFile: "/tmp/metamorphia-browser-selftest.txt",
            atomically: true, encoding: .utf8
        )
    }
#endif

#if DEBUG
    /// Headless verification hook: `--prompt-selftest "question"` submits the
    /// question through the real agent path (system prompt, middleware, LLM)
    /// and writes the final turn's text plus format checks (word count,
    /// LaTeX math presence) to /tmp/metamorphia-prompt-selftest.txt. This is
    /// how a build proves the model actually follows the reply-style rules —
    /// prompt wording can't be verified by compiling.
    private static func runPromptSelfTestIfRequested(viewModel: AICommandViewModel) {
        let arguments = CommandLine.arguments
        guard let flagIndex = arguments.firstIndex(of: "--prompt-selftest"),
              arguments.count > flagIndex + 1 else { return }
        let prompt = arguments[flagIndex + 1]

        Task { @MainActor in
            await viewModel.submit(
                prompt: prompt,
                systemPrompt: AICommandViewModel.defaultSystemPrompt
            )
            let reply = viewModel.conversation.last?.result ?? "NO REPLY"
            let words = reply.split(whereSeparator: \.isWhitespace).count
            // Mirrors ResultMessageBody.hasRenderableMath — would this reply
            // actually reach the LaTeX typesetting path?
            let renderable = MathSpanScanner.split(reply).contains {
                switch $0 {
                case .text: return false
                case .display: return true
                case .inline(let body): return MathSpanScanner.looksLikeMath(body)
                }
            }
            let report = """
            words=\(words)
            renderableMath=\(renderable ? "YES" : "NO")
            --- reply ---
            \(reply)
            """
            try? report.write(
                toFile: "/tmp/metamorphia-prompt-selftest.txt",
                atomically: true,
                encoding: .utf8
            )
            print("[PromptSelfTest] words=\(words) renderableMath=\(renderable)")
        }
    }
#endif

#if DEBUG
    /// Headless verification hook: `--calendar-selftest 2026-08-16 "Event
    /// Title"` runs the agent's calendar tool for that single day and writes
    /// the outcome to /tmp/metamorphia-calendar-selftest.txt. The app is
    /// LSUIElement (no capturable UI), so this file is the only way an
    /// automated build can prove calendar access works end to end —
    /// including the first-use TCC prompt the query triggers.
    private static func runCalendarSelfTestIfRequested() {
        let arguments = CommandLine.arguments
        guard let flagIndex = arguments.firstIndex(of: "--calendar-selftest"),
              arguments.count > flagIndex + 2 else { return }
        let date = arguments[flagIndex + 1]
        let title = arguments[flagIndex + 2]

        Task.detached(priority: .utility) {
            let tool = ReadMetamorphiaCalendarTool()
            let output: String
            do {
                output = try await tool.execute(arguments: "{\"date\": \"\(date)\", \"days\": 1}")
            } catch {
                output = "TOOL ERROR: \(error.localizedDescription)"
            }
            let found = output.localizedCaseInsensitiveContains(title)
            let report = """
            date=\(date)
            title=\(title)
            found=\(found ? "YES" : "NO")
            --- tool output ---
            \(output)
            """
            try? report.write(
                toFile: "/tmp/metamorphia-calendar-selftest.txt",
                atomically: true,
                encoding: .utf8
            )
            print("[CalendarSelfTest] \(found ? "FOUND" : "NOT FOUND"): \(title) on \(date)")
        }
    }
#endif

    // MARK: - Continuum entity back-fill

    private static func scheduleEntityBackfill(
        persistence: ConversationPersistenceService,
        aliasStore: EntityAliasStore,
        termFrequency: RollingTermFrequency
    ) {
        let backfillKey = "continuum.entityBackfillDone"
        guard !UserDefaults.standard.bool(forKey: backfillKey) else { return }

        Task.detached(priority: .utility) {
            let turns = await MainActor.run { persistence.turns }
            guard !turns.isEmpty else {
                await MainActor.run { UserDefaults.standard.set(true, forKey: backfillKey) }
                return
            }

            // Use the shared stores — no extra writer to entity-aliases.json.
            let extractor = EntityExtractor(aliasStore: aliasStore, termFrequency: termFrequency)

            for turn in turns {
                let text = turn.prompt
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let entities = await extractor.extract(text)
                guard !entities.isEmpty else { continue }

                await MainActor.run {
                    NotificationCenter.default.post(
                        Notification.continuumEntitiesExtracted(entities: entities, source: .backfill, text: text)
                    )
                }
            }

            await MainActor.run {
                UserDefaults.standard.set(true, forKey: backfillKey)
                print("[MetamorphiaBootstrap] Continuum entity back-fill complete — \(turns.count) turns processed.")
            }
        }
    }
}
