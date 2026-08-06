import AppKit
import AppIntents
import Foundation
#if canImport(MetamorphiaAgentKit)
import MetamorphiaAgentKit
#endif

/// Shared entrypoint for agent runs fired from AppIntents / Services menu.
/// Uses `AICommandViewModel.submit` when the command bar is idle so the run
/// is visible in the notch; falls back to a headless `AgentLoop.submit` if
/// the view model isn't reachable (early-launch, stub build, or VM busy
/// with a user-initiated turn we don't want to clobber).
@MainActor
enum MetamorphiaIntentEngine {

    static let defaultSystemPrompt = """
    You are Metamorphia, a macOS-native AI assistant embedded in the notch. \
    Respond concisely — 1–3 short paragraphs unless the task demands more. \
    When analyzing files, prefer direct observation via available tools over \
    guessing from the filename. Saying is not doing: never state that you \
    are opening, fetching, or performing anything unless the tool call that \
    does it is in this same response. If an action remains, call the tool \
    now — do not end your reply on a promise. Do not answer time-sensitive facts from \
    memory; for current/latest/recent/today/now facts, live office holders, \
    prices, schedules, news, laws, or other changing facts, call `search_web` \
    first when available. If a live-data tool is unavailable, say you cannot \
    verify the current answer instead of guessing. When an event or dated \
    commitment comes up (in mail, messages, or the question itself), check \
    the calendar for that date with `read_metamorphia_calendar` before \
    advising — name any conflict concretely instead of saying "if your \
    schedule allows", and when something must give way, propose moving the \
    flexible commitment (never one with their boss, a flight, or a medical \
    appointment) with `update_calendar_event` once the user agrees.
    """

    /// Fire an agent run and return the final text. If `showNotch` is true,
    /// the command bar is summoned so the user sees the turn stream live.
    /// `sessionID` — when non-nil, threads the phone's CloudKit session id
    /// into the run so interim + final TurnResult writes correlate to one
    /// thread. Nil for local/AppIntent-originated turns.
    static func run(
        prompt: String,
        systemPrompt: String = defaultSystemPrompt,
        sessionID: String? = nil,
        showNotch: Bool = true
    ) async -> String {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }

#if canImport(MetamorphiaAgentKit)
        let vm = MetamorphiaBootstrap.viewModel

        if showNotch, let vm, !vm.isProcessing {
            CommandBarCoordinator.shared.summon()
            await vm.submit(prompt: prompt, systemPrompt: systemPrompt, sessionID: sessionID)
            return vm.conversation.last?.result ?? ""
        }

        if let loop = MetamorphiaBootstrap.loop {
            // M9 fix (1): pass sessionID directly into submit so concurrent runs
            // each carry their own id; no shared mutable runSessionIdOverride needed.
            // FileConversationStore is injected at MetamorphiaBootstrap:~578.
            // Load the session's persisted history so phone turns continue the
            // same thread rather than starting from scratch each time.
            let previousMessages: [ChatMessage]
            if let sid = sessionID {
                previousMessages = await loop.loadMessages(sessionId: sid)
            } else {
                previousMessages = []
            }
            let outcome = await loop.submit(
                command: prompt,
                systemPrompt: systemPrompt,
                previousMessages: previousMessages,
                runSessionId: sessionID
            )
            return outcome.text
        }
#endif
        return "Metamorphia AI is not configured."
    }

    /// Builds the prompt used for the "analyze this file" flow. Agent tools
    /// (shell / AppleScript) read the file directly — we just hand over the
    /// path plus the user's question.
    static func analyzeFilePrompt(paths: [String], question: String?) -> String {
        let header: String
        switch paths.count {
        case 0: header = "(no file)"
        case 1: header = "File: \(paths[0])"
        default:
            let list = paths.map { "- \($0)" }.joined(separator: "\n")
            header = "Files:\n\(list)"
        }
        let trimmed = question?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ask = trimmed.isEmpty
            ? "Analyze the file(s) above and summarize what they contain, any notable findings, and anything the user should know."
            : trimmed
        return "\(header)\n\n\(ask)"
    }
}
