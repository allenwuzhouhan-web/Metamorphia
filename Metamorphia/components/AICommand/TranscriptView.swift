import SwiftUI
import AppKit
import MetamorphiaAgentKit

/// Scrollable transcript of all conversation turns. Every past turn stays
/// visible; only the last turn is "live" (and only while the FSM is in a
/// non-ready state). A live streaming turn shows a pulsing typing
/// indicator (iMessage-style); terminal turns show `ResultBubbleView` /
/// `ErrorBubbleView` gated on `isLive` so past turns never get haptics
/// or duplicate side effects.
struct TranscriptView: View {
    @ObservedObject var viewModel: AICommandViewModel

    /// Measured natural height of the transcript content. Drives the outer
    /// ScrollView's frame so it hugs short content (no black gap between
    /// input row and response) and only claims `transcriptMaxHeight` when
    /// the content would actually overflow it.
    @State private var measuredContentHeight: CGFloat = 0

    /// Last raw preference value, including ones the streaming quantizer
    /// skipped — committed verbatim when the stream ends so the settled
    /// frame is exact even if the final layout matches a skipped value.
    @State private var latestReportedHeight: CGFloat = 0

    /// Width available to a row, measured from the transcript itself. Bubbles
    /// are capped to this minus the far gutter — without a hard cap, one long
    /// unbreakable token (a file:// path) pushes the bubble past the panel
    /// edge and the text gets clipped by the notch window.
    @State private var availableWidth: CGFloat = 0

    /// FSM is in any non-ready state = the last turn is "live".
    private var hasActiveFSM: Bool {
        switch viewModel.inputBarState {
        case .ready: return false
        default: return true
        }
    }

    /// Ceiling for the scrollable transcript area, sized to fit inside
    /// the half-screen window cap enforced by
    /// `AppDelegate.calculateRequiredNotchSize` (commandBar branch).
    /// Half of visible − 20 (the window cap) − ~120pt of chrome (input row,
    /// paddings, corner clearance, shadow; kept conservative after the Clear
    /// header's removal). Beyond this the inner ScrollView scrolls.
    private var transcriptMaxHeight: CGFloat {
        let visible = NSScreen.main?.visibleFrame.height ?? 900
        return max(120, (visible - 20) / 2 - 120)
    }

    /// Effective transcript height: hug content when small, cap at
    /// `transcriptMaxHeight` when content would overflow. Without this, a
    /// SwiftUI ScrollView with `.frame(maxHeight:)` greedily claims the
    /// full max in its scroll axis, leaving a tall black gap below short
    /// responses.
    private var effectiveTranscriptHeight: CGFloat {
        if viewModel.isResponseCompacted { return 44 }
        let measured = max(measuredContentHeight, 1)
        return min(measured, transcriptMaxHeight)
    }

    /// A turn is "research" if the user explicitly picked the research
    /// choice card (prompt re-entered with `[deep research]` /
    /// `[light research]`). These prompts are long-running and yield
    /// structured documents, so the Word-doc affordance is always shown.
    private func isResearchTurn(_ turn: AICommandViewModel.Turn) -> Bool {
        turn.prompt.hasPrefix("[deep research] ") ||
        turn.prompt.hasPrefix("[light research] ")
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(viewModel.conversation.enumerated()), id: \.element.id) { idx, turn in
                        turnRow(turn: turn, isLast: idx == viewModel.conversation.count - 1)
                            .id(turn.id)
                    }
                }
                .padding(.vertical, 4)
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .preference(
                                key: TranscriptContentHeightKey.self,
                                value: proxy.size.height
                            )
                            .preference(
                                key: TranscriptContentWidthKey.self,
                                value: proxy.size.width
                            )
                    }
                )
            }
            .frame(height: effectiveTranscriptHeight)
            // Preference callbacks are @Sendable and may land off the main
            // actor; hop explicitly before touching @State.
            .onPreferenceChange(TranscriptContentWidthKey.self) { value in
                Task { @MainActor in
                    if abs(availableWidth - value) > 0.5 { availableWidth = value }
                }
            }
            .onPreferenceChange(TranscriptContentHeightKey.self) { value in
                // While the last turn streams, quantize growth so the notch
                // window isn't spring-resized on every wrapped line (~10 Hz
                // during a long reply — visible as whole-bar lag). The exact
                // height is committed when the stream ends (see onChange of
                // isStreaming below).
                latestReportedHeight = value
                let threshold: CGFloat = (viewModel.conversation.last?.isStreaming ?? false) ? 16 : 0.5
                if abs(measuredContentHeight - value) > threshold {
                    measuredContentHeight = value
                }
            }
            // Guaranteed clear path with zero visible chrome: bubbles carry
            // their own richer menus, and this outer menu catches right-
            // clicks on rich cards and empty transcript area.
            .contextMenu {
                Button("Clear Conversation") { viewModel.clearConversation() }
            }
            .onChange(of: viewModel.conversation.count) { _, _ in
                if let last = viewModel.conversation.last {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.9)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .onChange(of: viewModel.conversation.last?.isStreaming ?? false) { _, stillStreaming in
                if !stillStreaming, let last = viewModel.conversation.last {
                    // Commit the exact final height the quantizer may have
                    // skipped, then settle the scroll with one spring.
                    if abs(measuredContentHeight - latestReportedHeight) > 0.5 {
                        measuredContentHeight = latestReportedHeight
                    }
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.9)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    // MARK: - Turn row

    /// Minimum empty gutter on the far side of a bubble, so neither side's
    /// bubble can span the full row — the Messages silhouette.
    private static let bubbleGutter: CGFloat = 48

    /// Hard ceiling on bubble width. Falls back to `.infinity` before the
    /// first measurement so nothing collapses on the first frame.
    private var maxBubbleWidth: CGFloat {
        availableWidth > 0 ? max(120, availableWidth - Self.bubbleGutter) : .infinity
    }

    @ViewBuilder
    private func turnRow(turn: AICommandViewModel.Turn, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            sentBubble(turn.prompt)
            bubble(turn: turn, isLast: isLast)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Choice cards re-enter prompts with routing sentinels the user never
    /// typed. Hide them in the bubble; the model keeps the full string
    /// (`isResearchTurn` and the mode detectors key off it).
    private static let promptSentinels = [
        "[deep research] ", "[light research] ",
        "[browser visible] ", "[browser background] "
    ]

    private func displayPrompt(_ prompt: String) -> String {
        for sentinel in Self.promptSentinels where prompt.hasPrefix(sentinel) {
            return String(prompt.dropFirst(sentinel.count))
        }
        return prompt
    }

    /// The user's prompt as a sent bubble: blue fill, right-aligned,
    /// hugging its content.
    @ViewBuilder
    private func sentBubble(_ rawPrompt: String) -> some View {
        let prompt = displayPrompt(rawPrompt)
        HStack(spacing: 0) {
            Spacer(minLength: Self.bubbleGutter)
            Text(prompt)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(.white)
                .textSelection(.enabled)
                // No maxWidth frame here: a frame is greedy up to its max
                // and sits UNDER the background, so it stretched the blue
                // fill across the row even for a two-letter prompt. The
                // leading Spacer's minLength already caps the wrap width;
                // the text hugs and the bubble hugs the text.
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(red: 0.04, green: 0.52, blue: 1.0))
                )
                .contextMenu {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                    }
                }
        }
    }

    /// Left-aligns a reply bubble while reserving the trailing gutter.
    @ViewBuilder
    private func receivedRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 0) {
            content()
                .frame(maxWidth: maxBubbleWidth, alignment: .leading)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Bubble selection

    @ViewBuilder
    private func bubble(turn: AICommandViewModel.Turn, isLast: Bool) -> some View {
        let isLive = isLast && hasActiveFSM
        let isErrorTurn = turn.isError ||
            (isLive && { if case .error = viewModel.inputBarState { return true } else { return false } }())

        if isLive && turn.isStreaming {
            // iMessage-style: only a pulsing typing indicator while the
            // reply is being generated — no partial text, no tool pills.
            // The finished bubble replaces it in one step on completion.
            receivedRow { TypingIndicatorBubble() }
        } else if isErrorTurn {
            let message: String = {
                if isLive, case .error(let m) = viewModel.inputBarState { return m }
                return turn.result
            }()
            receivedRow {
                ErrorBubbleView(
                    message: message,
                    trace: turn.trace,
                    isLive: isLive,
                    onClear: { viewModel.clearConversation() }
                )
            }
        } else {
            let message: String = {
                if isLive, case .result(let m) = viewModel.inputBarState { return m }
                return turn.result
            }()
            if message.isEmpty {
                // Rich-card-only turn (live or past): the card is the whole
                // answer — an empty gray bubble above it is just a blob.
                if let content = turn.richContent {
                    richContentView(content, turnID: turn.id)
                } else {
                    EmptyView()
                }
            } else {
                let isReviewTurn: Bool = {
                    if case .documentReview = turn.richContent { return true }
                    if case .documentRecheck = turn.richContent { return true }
                    return false
                }()
                VStack(alignment: .leading, spacing: 8) {
                    receivedRow {
                        ResultBubbleView(
                            message: message,
                            trace: turn.trace,
                            isLive: isLive,
                            isResearchResult: isResearchTurn(turn),
                            suppressDocumentExport: isReviewTurn,
                            onClear: { viewModel.clearConversation() },
                            onOpenAsDocument: {
                                viewModel.openLastResultAsDocument(turnID: turn.id)
                            }
                        )
                    }
                    if let content = turn.richContent {
                        richContentView(content, turnID: turn.id)
                    }
                }
            }
        }
    }


    private func richContentView(_ content: RichTurnContent, turnID: UUID) -> RichTurnContentView {
        RichTurnContentView(
            content: content,
            onDocumentReviewAction: { action in
                await viewModel.handleRichContentAction(turnID: turnID, action: action)
            },
            onDocumentRecheck: {
                await viewModel.handleRecheck(turnID: turnID)
            },
            onPowerPointRewriteAction: { action in
                await viewModel.handlePowerPointRewriteAction(turnID: turnID, action: action)
            },
            onPowerPointDesignAction: { action in
                await viewModel.handlePowerPointDesignAction(turnID: turnID, action: action)
            },
            onPowerPointDirectEditAction: { action in
                await viewModel.handlePowerPointDirectEditAction(turnID: turnID, action: action)
            },
            onPowerPointFinishAction: { action in
                await viewModel.handlePowerPointFinishAction(turnID: turnID, action: action)
            },
            onExcelAnalysisAction: { action in
                await viewModel.handleExcelAnalysisAction(turnID: turnID, action: action)
            }
        )
    }

}

private struct TranscriptContentWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct TranscriptContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// iMessage-style typing indicator: three dots pulsing in a staggered
/// wave inside a received bubble. Purely decorative — state is carried
/// by the input row's status label.
private struct TypingIndicatorBubble: View {
    @State private var pulsing = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.white.opacity(0.55))
                    .frame(width: 7, height: 7)
                    .scaleEffect(pulsing ? 1.0 : 0.6)
                    .opacity(pulsing ? 1.0 : 0.4)
                    .animation(
                        .easeInOut(duration: 0.55)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * 0.18),
                        value: pulsing
                    )
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.16))
        )
        .onAppear { pulsing = true }
    }
}
