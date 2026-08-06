import Foundation
#if canImport(MetamorphiaAgentKit)
import MetamorphiaAgentKit
#endif

/// Queries typed one after another are one thought, not a conversation.
///
/// Sending a query and immediately typing again means the first one wasn't
/// the whole ask. Answering it on its own is worse than useless — it burns a
/// turn, and every later query then arrives as a follow-up to an answer the
/// user never wanted. This holds the reply back instead, folds the next query
/// into the same thought, and lets one run answer all of them.
///
/// Two gates make that possible:
///
/// - **Reveal floor** — no answer appears less than ``revealFloor`` after it
///   was asked for. A reply that lands in 300ms slams the door on a
///   half-finished thought before the user's hands reach the keyboard, so
///   fast answers wait out the rest of the second.
/// - **Hold** — a keystroke during a run latches that gate open. The reply
///   stays behind the typing indicator until the user either submits (folding
///   both queries into one run) or goes quiet for ``holdWindow``.
///
/// Owned by `AICommandViewModel`; every member is main-actor-bound, so the
/// waiter list needs no locking.
@MainActor
final class ContinuedThought {

    /// Shortest time between a submit and its answer becoming visible.
    static let revealFloor: Duration = .seconds(1)

    /// How long a held answer waits for the rest of the thought. Re-armed by
    /// every keystroke and every submit, so it measures silence, not age —
    /// a user still typing at 40s is still mid-thought.
    static let holdWindow: Duration = .seconds(15)

    /// Every query folded into the thought currently being answered, oldest
    /// first. Empty when no run is open.
    private(set) var prompts: [String] = []

    /// Bumped by each ``open(prompt:)``. A run captures this at submit and
    /// re-checks it after every await: a mismatch means the user has since
    /// superseded that run, and its results must be dropped rather than
    /// painted over the successor's turn.
    private(set) var generation: Int = 0

    private let clock = ContinuousClock()
    private var floorEndsAt: ContinuousClock.Instant?
    private var renderedThrough = 0
    private var isHeld = false
    private var expiry: Task<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// True from the moment a query is submitted until its answer has been
    /// revealed (or superseded). While open, terminal display events are
    /// parked rather than painted — the transcript keeps pulsing.
    var isOpen: Bool { !prompts.isEmpty }

    /// True once a second query has folded in: the run in flight is answering
    /// all of them at once.
    var isFolded: Bool { prompts.count > 1 }

    /// Queries that have been folded in but have no bubble in the transcript
    /// yet, oldest first. A query superseded while its run was still doing
    /// pre-flight work never reached the point where its turn is appended —
    /// it is still part of the thought, so the user must still see they asked
    /// it.
    var promptsAwaitingBubbles: [String] {
        Array(prompts.dropFirst(renderedThrough))
    }

    /// True while an answer must not be shown yet — either the floor hasn't
    /// elapsed or the user is mid-thought.
    var isRevealBlocked: Bool {
        if isHeld { return true }
        if let floorEndsAt, clock.now < floorEndsAt { return true }
        return false
    }

    // MARK: - Lifecycle

    /// Start (or extend) the thought with a freshly submitted query. Resets
    /// the floor and clears any hold: the user just committed this query, so
    /// the countdown to its answer starts over. Wakes anything waiting on the
    /// previous generation so it can notice it has been superseded.
    func open(prompt: String) {
        generation &+= 1
        prompts.append(prompt)
        floorEndsAt = clock.now.advanced(by: Self.revealFloor)
        isHeld = false
        armExpiry()
        wakeWaiters()
    }

    /// Every query folded in so far now has a bubble in the transcript.
    func markPromptsRendered() {
        renderedThrough = prompts.count
    }

    /// The user typed while a run was open — hold the answer back.
    func hold() {
        guard isOpen else { return }
        isHeld = true
        armExpiry()
    }

    /// The thought is finished: its answer has been revealed, or the run was
    /// cancelled outright. Safe to call more than once.
    func close() {
        prompts = []
        renderedThrough = 0
        floorEndsAt = nil
        isHeld = false
        expiry?.cancel()
        expiry = nil
        wakeWaiters()
    }

    // MARK: - Gate

    /// Suspends until the answer for the current run may be shown: past the
    /// floor, and not held. Returns immediately once the thought is closed or
    /// superseded — callers re-check ``generation`` afterwards.
    func waitForReveal() async {
        if let floorEndsAt {
            let remaining = clock.now.duration(to: floorEndsAt)
            if remaining > .zero {
                try? await clock.sleep(for: remaining)
            }
        }
        while isHeld {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    // MARK: - Folded command

    /// The command for a run that is answering several queries at once. Nil
    /// for a single-query thought — the caller keeps its own prompt, which
    /// has already been slash-resolved and attachment-decorated.
    func foldedCommand() -> String? {
        guard isFolded else { return nil }
        let numbered = prompts.enumerated()
            .map { "\($0.offset + 1). \($0.element)" }
            .joined(separator: "\n")
        return """
        The user typed these back to back, finishing one thought:

        \(numbered)

        They are one request, not a list of separate questions. Later lines \
        correct or extend earlier ones where they conflict. Answer the whole \
        thing once, in a single reply, without working through them one at a \
        time and without restating what each line asked for.
        """
    }

#if canImport(MetamorphiaAgentKit)
    /// Drops the trailing history entries that repeat the queries this run is
    /// already carrying in its own command. Without this the model sees each
    /// folded query twice — once as an unanswered user message, once inside
    /// the folded command — and starts apologising for the gap.
    func trimmingFoldedPrompts(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard isFolded else { return messages }
        let folded = Set(prompts)
        var trimmed = messages
        while let last = trimmed.last, last.role == "user",
              let content = last.content, folded.contains(content) {
            trimmed.removeLast()
        }
        return trimmed
    }
#endif

    // MARK: - Private

    private func armExpiry() {
        expiry?.cancel()
        let clock = self.clock
        expiry = Task { [weak self] in
            try? await clock.sleep(for: Self.holdWindow)
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    /// The thought went quiet — stop holding and let the answer through. The
    /// run itself is untouched; only the gate opens.
    private func release() {
        isHeld = false
        expiry = nil
        wakeWaiters()
    }

    private func wakeWaiters() {
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}
