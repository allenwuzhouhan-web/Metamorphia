/*
 * Metamorphia
 * Background result delivery.
 *
 * The silent-interruption channel: when a scheduled/unattended agent run
 * finishes, its result must reach the user without stealing focus or
 * interrupting whatever they're doing. Every ambient surface in the app is
 * pull-shaped; this queue is the one push-shaped seam, and it pushes gently —
 *
 *   1. a transcript turn (appendBackgroundTurn — never summons the bar; sets
 *      hasUnseenCompletion so the minimized dot turns green),
 *   2. a whisper-style result card (ResultCardPresenter), only when the user
 *      isn't protected by DND or deep in flow.
 *
 * Deliberately NOTHING renders in or expands the closed notch — the Pulse
 * chip was removed 2026-08-05 at the user's request.
 *
 * `BackgroundDeliveryPolicy` (package, tested) decides what fires; held/quiet
 * results stay queued — deferred, never dropped — and flush on the scheduler
 * tick, on wake, and when DND clears.
 */

import AppKit
import Combine
import Foundation
import MetamorphiaAgentKit

struct BackgroundResult: Identifiable {
    let id = UUID()
    let taskTitle: String
    /// Full result text — becomes the transcript turn body.
    let body: String
    /// One line for the card and the Pulse chip.
    let summary: String
    let richContent: RichTurnContent?
    let isError: Bool
    let routineKey: String?
    let createdAt: Date

    /// Results older than this still reach the transcript and chip, but no
    /// longer ambush the user with a card.
    static let cardFreshness: TimeInterval = 2 * 3600
}

@MainActor
final class BackgroundResultQueue {
    static let shared = BackgroundResultQueue()

    private var queue: [BackgroundResult] = []
    private weak var viewModel: AICommandViewModel?
    private var dndCancellable: AnyCancellable?

    private init() {}

    func configure(viewModel: AICommandViewModel) {
        self.viewModel = viewModel
        // DND clearing is a natural "you're back" moment — flush then.
        dndCancellable = DoNotDisturbManager.shared.$isDoNotDisturbActive
            .removeDuplicates()
            .filter { !$0 }
            .sink { [weak self] _ in self?.flushIfAllowed() }
    }

    func enqueue(_ result: BackgroundResult) {
        queue.append(result)
        flushIfAllowed()
    }

    var pendingCount: Int { queue.count }

    /// Deliver whatever the current moment allows. Check + append stay in one
    /// synchronous MainActor scope so a user run can't start between the
    /// decision and the transcript mutation.
    func flushIfAllowed() {
        guard !queue.isEmpty, let viewModel else { return }

        let decision = BackgroundDeliveryPolicy.decide(
            dndActive: DoNotDisturbManager.shared.focusSuppressionActive,
            isUserRunInFlight: viewModel.isProcessing,
            idleSeconds: InputIdleSensor.defaultIdleReader(),
            attentionScore: AttentionModel.shared.currentScore
        )
        guard decision != .hold else { return }

        // One card per flush, oldest first; stale results skip the card but
        // still land in the transcript and chip.
        var presentedCard = false
        while let result = queue.first {
            let wantsCard = decision == .deliverAll && !presentedCard
                && Date().timeIntervalSince(result.createdAt) < BackgroundResult.cardFreshness
            queue.removeFirst()
            deliver(result, withCard: wantsCard)
            if wantsCard { presentedCard = true }
        }
    }

    private func deliver(_ result: BackgroundResult, withCard: Bool) {
        guard let viewModel else { return }

        viewModel.appendBackgroundTurn(
            taskTitle: result.taskTitle,
            body: result.body,
            richContent: result.richContent,
            isError: result.isError
        )

        guard withCard else { return }
        ResultCardPresenter.shared.present(
            title: result.isError ? "Scheduled task failed" : result.taskTitle,
            body: result.summary
        ) {
            CommandBarCoordinator.shared.summon()
        }
    }
}
