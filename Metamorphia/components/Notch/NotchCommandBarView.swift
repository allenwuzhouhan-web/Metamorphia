import SwiftUI
import AppKit

/// Command Bar tab — renders inside the notch when
/// `coordinator.currentView == .commandBar`. There is no separate window;
/// open/close, position, and shape come from `MetamorphiaWindow` +
/// `MetamorphiaViewModel.open()/close()`.
///
/// Visual language mirrors Messages: one frosted input capsule (attach
/// button, prompt field, mic, send) and — once there's a conversation —
/// chat bubbles below. Starting fresh lives in the transcript's right-click
/// menu (Clear Conversation). Mid-run state is carried by the status label
/// and the Siri thinking cluster alone.
///
/// Structural open/close motion is owned by the notch container. This view
/// avoids a second entrance transform so command-bar summon uses the same
/// full-open mechanism as the music home surface.
struct NotchCommandBarView: View {
    @ObservedObject var viewModel: AICommandViewModel
    @EnvironmentObject var notchVM: MetamorphiaViewModel
    @FocusState private var inputFocused: Bool

    /// True while a file drag is hovering over the input row.
    @State private var isDragHovering: Bool = false

    /// Mirrors the AppKit text view's measured height so the row grows with
    /// wrapped lines instead of clipping them inside SwiftUI's multiline
    /// TextField layout.
    @State private var inputTextHeight: CGFloat = 25

    /// One spring for every structural change — enter, grow, shrink,
    /// response-arrived. Matches the notch's open/close spring so every
    /// motion lands on the same frame.
    private static let fluidSpring = Animation.spring(response: 0.42, dampingFraction: 0.86, blendDuration: 0)

    /// Quick fade for incidental state (suggestion list, trailing control
    /// swaps, status label changes). Short and axisless so it never reads
    /// as its own event.
    private static let quickFade = Animation.easeOut(duration: 0.2)

    init(viewModel: AICommandViewModel) {
        self.viewModel = viewModel
    }

    private var hasResponse: Bool {
        viewModel.conversation.last != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Capsule and transcript share the same 18pt horizontal bounds
            // so the bar's rounded corners line up with the bubbles below.
            inputRow

#if canImport(MetamorphiaAgentKit)
            if !viewModel.slashSuggestions.isEmpty {
                SkillSuggestionListView(
                    suggestions: viewModel.slashSuggestions,
                    selectedIndex: viewModel.selectedSuggestionIndex,
                    onSelect: { suggestion in viewModel.insertSuggestion(suggestion) }
                )
                .padding(.top, 8)
                .transition(.opacity)
            }
#endif

            // MARK: - State-driven cards (T7/T8/… placeholders)
            stateDrivenSection

            if !viewModel.conversation.isEmpty {
                TranscriptView(viewModel: viewModel)
                    .padding(.top, 10)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        // Tight bottom padding so the response bubble sits right above
        // the notch's bottom curve. The outer 12pt mainLayout padding +
        // 18pt shadow inset already give the bubble a comfortable
        // landing zone — anything more turns into dead black space.
        .padding(.bottom, hasResponse ? 6 : 10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        // Measure the content height and publish it upward. The VM
        // debounces so the notch resizes in one spring pass instead of
        // per-keystroke stutter.
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: CommandBarContentHeightKey.self,
                    value: proxy.size.height
                )
            }
        )
        .onPreferenceChange(CommandBarContentHeightKey.self) { height in
            viewModel.updatePreferredHeight(height)
        }
        .onAppear {
            inputFocused = true
            // Phase 10: inject any staged response before the view renders
            // so the user sees it without a round-trip. The call is
            // synchronous on the MainActor and returns in < 1 ms.
            viewModel.consumeStagedResponse()
            // If a reviewed document's comments were cleared while we were away,
            // run the verification pass.
            viewModel.checkArmedRecheckOnAppear()
            DispatchQueue.main.async {
                inputFocused = true
            }
        }
        // The prompt field is torn down in non-editable states; when an
        // editable state returns (result, error, ready) the recreated
        // NSTextView needs focus handed back explicitly.
        .onChange(of: viewModel.inputBarState.animationPhase) { _, _ in
            if isEditable(viewModel.inputBarState) {
                DispatchQueue.main.async { inputFocused = true }
            }
        }
        // Typing while the agent is working means the question sent a moment
        // ago wasn't the whole question. Hold its answer back.
        .onChange(of: viewModel.currentInput) { _, draft in
            guard !draft.isEmpty else { return }
            viewModel.noteContinuedTyping()
        }
        .onExitCommand {
            if case .voiceListening = viewModel.inputBarState {
                // T5: voice-cancel path — preserve as-is.
                viewModel.voiceController?.cancel()
            } else if case .researchChoice = viewModel.inputBarState {
                // T7: dismiss research choice card; original text stays in currentInput.
                viewModel.cancelChoice()
            } else if case .browserChoice = viewModel.inputBarState {
                // T7: dismiss browser choice card; original text stays in currentInput.
                viewModel.cancelChoice()
            } else if case .purposeQuestion = viewModel.inputBarState {
                // Dismiss the purpose question; original text stays in currentInput.
                viewModel.cancelChoice()
            } else {
                CommandBarCoordinator.shared.dismiss()
            }
        }
        .animation(Self.fluidSpring, value: hasResponse)
        // Key on the coarse phase, not the full state — otherwise every streamed
        // token (which changes `streaming`'s payload) re-arms the spring across
        // the whole subtree and freezes the UI for the response's duration.
        .animation(Self.fluidSpring, value: viewModel.inputBarState.animationPhase)
        .animation(Self.fluidSpring, value: viewModel.currentAgent.id)
#if canImport(MetamorphiaAgentKit)
        .animation(Self.quickFade, value: viewModel.slashSuggestions.map(\.id))
        .animation(Self.fluidSpring, value: viewModel.pendingSkillProposal)
#endif
    }

    // MARK: - State-driven cards (T7/T8/… placeholders)

    @ViewBuilder
    private var stateDrivenSection: some View {
        switch viewModel.inputBarState {
        case .researchChoice(let query):
            ResearchChoiceCard(
                query: query,
                onPickDeep: { viewModel.submitResearch(query: query, mode: .deep) },
                onPickLight: { viewModel.submitResearch(query: query, mode: .light) },
                onCancel: { viewModel.cancelChoice() }
            )
        case .browserChoice(let query):
            BrowserChoiceCard(
                query: query,
                onPickVisible: { viewModel.submitBrowserTask(query: query, visible: true) },
                onPickBackground: { viewModel.submitBrowserTask(query: query, visible: false) },
                onCancel: { viewModel.cancelChoice() }
            )
        case .purposeQuestion(let question, let originalPrompt):
            PurposeQuestionCard(
                question: question,
                onSubmit: { purpose in
                    viewModel.submitReviewWithPurpose(originalPrompt: originalPrompt, purpose: purpose)
                },
                onCancel: { viewModel.cancelChoice() }
            )
        case .thoughtRecall:
            // TODO: T8 — ThoughtRecallCard.
            EmptyView()
        case .newsBriefing:
            // TODO: T9 — NewsBriefingCard.
            EmptyView()
        case .coworkingSuggestion:
            // TODO: T10 — CoworkingSuggestionCard.
            EmptyView()
        case .healthCard:
            // TODO: T11 — health check card.
            EmptyView()
        case .voiceListening(let partial):
            VoiceListeningRow(
                partial: partial,
                onCancel: { [weak viewModel] in
                    viewModel?.voiceController?.cancel()
                }
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
            .padding(.top, 6)
        case .ready, .processing, .planning, .executing, .streaming,
             .result, .error:
            EmptyView()
        }
    }

    // MARK: - Stub warning

    private var stubWarning: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange.opacity(0.85))
                .font(.system(size: 11))
            Text("AI backend not linked — rebuild with MetamorphiaAgentKit.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Input row

    /// Corner radius of the visible input capsule. At single-line height
    /// (25pt text + 2×7pt padding) this reads as a true capsule; multiline
    /// growth keeps the same continuous corners instead of ballooning.
    private static let barCornerRadius: CGFloat = 20

    private var inputRow: some View {
        HStack(alignment: .top, spacing: 10) {
            attachFilesButton

            // Hide the agent pill when the user hasn't switched off the
            // default General profile — the label adds visual noise and
            // crowds the TextField on narrow notches.
            if viewModel.currentAgent.id != AgentProfile.general.id {
                AgentPickerView(
                    activeAgent: viewModel.currentAgent,
                    profiles: AgentRegistry.shared.allProfiles(),
                    onSelect: { viewModel.setActiveAgent($0) }
                )
                .transition(.opacity)
            }

            if !viewModel.attachedFiles.isEmpty {
                AttachmentBadgeView(
                    count: viewModel.attachedFiles.count,
                    onClear: { viewModel.clearAttachments() }
                )
                .transition(.scale.combined(with: .opacity))
                .padding(.top, 1)
            }

            if isEditable(viewModel.inputBarState) {
                ZStack(alignment: .topLeading) {
                    if viewModel.currentInput.isEmpty {
                        Text(inputPlaceholder)
                            .font(.system(size: 16, weight: .regular))
                            .foregroundStyle(.white.opacity(0.28))
                            .padding(.top, 3)
                            .allowsHitTesting(false)
                    }

                    CommandBarPromptInput(
                        text: $viewModel.currentInput,
                        measuredHeight: $inputTextHeight,
                        isFocused: inputFocused,
                        onSubmit: submit,
                        onMoveUp: {
#if canImport(MetamorphiaAgentKit)
                            guard !viewModel.slashSuggestions.isEmpty else { return false }
                            viewModel.moveSelection(-1)
                            return true
#else
                            false
#endif
                        },
                        onMoveDown: {
#if canImport(MetamorphiaAgentKit)
                            guard !viewModel.slashSuggestions.isEmpty else { return false }
                            viewModel.moveSelection(1)
                            return true
#else
                            false
#endif
                        },
                        onTab: {
#if canImport(MetamorphiaAgentKit)
                            guard !viewModel.slashSuggestions.isEmpty else { return false }
                            return viewModel.acceptSelectedSuggestion()
#else
                            false
#endif
                        },
                        onReturn: {
#if canImport(MetamorphiaAgentKit)
                            guard !viewModel.slashSuggestions.isEmpty else { return false }
                            return viewModel.acceptSelectedSuggestion()
#else
                            false
#endif
                        },
                        onEscape: {
#if canImport(MetamorphiaAgentKit)
                            if !viewModel.slashSuggestions.isEmpty {
                                viewModel.currentInput += " "
                                return true
                            }
#endif
                            return false
                        }
                    )
                    .frame(height: inputTextHeight)
                }
                // Explicit fill so the editor always claims the
                // remaining horizontal room, even while empty.
                .frame(minHeight: inputTextHeight)
                .layoutPriority(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(CommandBarStateHelpers.statusText(for: viewModel.inputBarState))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // minHeight matches the editable field's single-line
                    // height so the capsule doesn't jump between states,
                    // and vertically centers the label against the buttons.
                    .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
                    .transition(.opacity)
            }

            trailingControls
                .animation(Self.quickFade, value: viewModel.isProcessing)
                .animation(Self.quickFade, value: hasDraft)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(barBackdrop)
        .overlay(
            RoundedRectangle(cornerRadius: Self.barCornerRadius, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(isDragHovering ? 0.6 : 0), lineWidth: 1.5)
                .animation(.easeOut(duration: 0.15), value: isDragHovering)
        )
        // A click anywhere on the capsule (padding, gaps between controls)
        // lands in the prompt field — the visible bar should behave as one
        // big text target. Buttons still win their own hit areas.
        .contentShape(RoundedRectangle(cornerRadius: Self.barCornerRadius, style: .continuous))
        .onTapGesture { inputFocused = true }
        .onDrop(of: ["public.file-url"], isTargeted: $isDragHovering) { providers in
            handleFileDrop(providers)
        }
    }

    /// The capsule's frosted backdrop — what visually separates the bar
    /// from the transcript below. Plain in-window fills (not a SwiftUI
    /// Material: in this transparent notch window a material would sample
    /// the wallpaper behind the window and punch a bright hole in the
    /// black panel). Every layer uses the same continuous shape so no
    /// corner peeks past another.
    private var barBackdrop: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Self.barCornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.09))
            RoundedRectangle(cornerRadius: Self.barCornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        var pendingURLs: [URL] = []
        let pendingURLsLock = NSLock()
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    pendingURLsLock.lock(); pendingURLs.append(url); pendingURLsLock.unlock()
                }
            }
        }
        group.notify(queue: .main) {
            guard !pendingURLs.isEmpty else { return }
            viewModel.attachFiles(urls: pendingURLs)
        }
        return true
    }

    /// The field is editable in:
    ///   - `.ready` (user is composing)
    ///   - `.thoughtRecall` (later task — user can type over the recall prompt)
    ///   - `.result` / `.error` (T2 — the response lives in its own bubble
    ///     below, so the pill returns to the editable TextField immediately
    ///     so the user can type the next question without an extra tap or
    ///     keystroke to re-focus)
    /// Every other state shows the status label.
    private func isEditable(_ state: InputBarState) -> Bool {
        switch state {
        case .ready, .thoughtRecall, .result, .error: return true
        // The field stays live for the whole run. Typing while the agent
        // works is how the user finishes a thought they sent too early —
        // `ContinuedThought` holds the reply back and folds the next query
        // into the same answer. Losing the field mid-run made that
        // impossible. The status label moves to the placeholder.
        case .processing, .planning, .executing, .streaming: return true
        default: return false
        }
    }

    /// Placeholder text for the empty field: the run's status while the agent
    /// is working, the standing invitation otherwise.
    private var inputPlaceholder: String {
        let status = CommandBarStateHelpers.statusText(for: viewModel.inputBarState)
        return status.isEmpty ? "Ask Metamorphia" : status
    }

    private var hasDraft: Bool {
        !viewModel.currentInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True when the mic button should exist at all: the voice stack is
    /// wired and the user has voice turned on in Settings. Without both,
    /// showing a mic would promise a feature that silently no-ops.
    private var voiceIsAvailable: Bool {
#if canImport(MetamorphiaAgentKit)
        viewModel.voiceController != nil && VoiceService.shared.isEnabled
#else
        false
#endif
    }

    /// Leading attach button — opens the file picker and stages the
    /// selection as attachments for the next prompt (same pipeline as
    /// drag-and-drop onto the bar). Disabled mid-run because attachments
    /// are consumed at submit time.
    private var attachFilesButton: some View {
        Button {
            presentAttachPanel()
        } label: {
            Image(systemName: "doc.badge.plus")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isProcessing)
        .opacity(viewModel.isProcessing ? 0.3 : 1)
        .help("Add files")
    }

    private func presentAttachPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.begin { [weak viewModel] response in
            guard response == .OK, let viewModel, !panel.urls.isEmpty else { return }
            viewModel.attachFiles(urls: panel.urls)
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        if viewModel.isProcessing {
            HStack(spacing: 8) {
                // The send arrow's slot becomes the Siri working cluster for
                // the whole run; a click on it still stops.
                Button {
                    Task { await viewModel.cancel() }
                } label: {
                    SiriThinkingIndicator(diameter: 24)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Stop")

                // A draft typed mid-run is the rest of the same thought, so
                // it needs a way out that isn't the Return key alone.
                if hasDraft {
                    Button(action: submit) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.black.opacity(0.85))
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.white.opacity(0.92)))
                    }
                    .buttonStyle(.plain)
                    .help("Send")
                }
            }
            .transition(.scale(scale: 0.6).combined(with: .opacity))
        } else if isEditable(viewModel.inputBarState) {
            // Mic + send exist only alongside the editable field. In the
            // choice/voice states their targets are ambiguous (the draft is
            // parked for the choice card, the mic is already live) — the
            // cards and VoiceListeningRow carry their own controls.
            HStack(spacing: 8) {
                // Compose — fresh conversation. Editable states can't be
                // .voiceListening, so no mic teardown is needed here.
                Button {
                    viewModel.clearConversation()
                } label: {
                    Image(systemName: "plus.bubble")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("New conversation")

                if voiceIsAvailable {
                    Button {
#if canImport(MetamorphiaAgentKit)
                        viewModel.activateVoice()
#endif
                    } label: {
                        Image(systemName: "mic")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(width: 24, height: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Voice input")
                }

                // Filled circle lights up once there's something to send.
                Button(action: submit) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(hasDraft ? Color.black.opacity(0.85) : Color.white.opacity(0.35))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(hasDraft ? 0.92 : 0.12)))
                }
                .buttonStyle(.plain)
                .disabled(!hasDraft)
                .help("Send")
            }
            .transition(.opacity)
        }
    }

    // MARK: - Helpers

    private func submit() {
        guard isEditable(viewModel.inputBarState) else { return }
        let prompt = viewModel.currentInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        // Clear synchronously rather than waiting for `submit` to do it on
        // the next runloop hop: a second Return in the same frame would
        // otherwise read the same draft and send it twice. A mid-run submit
        // is legitimate now (it folds into the thought), so the old
        // in-flight latch can't be the guard against that.
        viewModel.currentInput = ""
        Task {
            await viewModel.submitTyped(prompt: prompt, systemPrompt: systemPromptForContext())
        }
    }

    private func systemPromptForContext() -> String {
        // Single source of truth — includes the user's actual macOS short
        // name and home directory so the agent can't invent fake user
        // paths and refuse to open the user's own files.
        AICommandViewModel.defaultSystemPrompt
    }
}

private struct VoiceListeningRow: View {
    let partial: String
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.purple.opacity(0.9))
                .symbolEffect(.variableColor.iterative, options: .repeating)

            Text(partial.isEmpty ? "Listening…" : partial)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .buttonStyle(.plain)
            .help("Cancel voice listening (Esc)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.purple.opacity(0.12))
        )
    }
}
