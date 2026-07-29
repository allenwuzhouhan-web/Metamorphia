/*
 * Metamorphia
 * Copyright (C) 2024-2026 Metamorphia Contributors
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <https://www.gnu.org/licenses/>.
 */

import Foundation
import MetamorphiaAgentKit

/// Tiered local-command dispatcher.
///
/// Priority:
///   Tier 1 — Five pattern matchers (timer, note, dictionary, web-nav, music).
///   Tier 2 — SmartCalculator (unit-aware math, zero API calls).
///   Fall-through → caller sends to AgentLoop.
///
/// There used to be a Tier 3 — a 288-entry canned FormulaDatabase — but its
/// Unicode plain-text answers bypassed both the reply-style rules and the
/// LaTeX typesetting pipeline (the user saw un-rendered `√(b² − 4ac)` serif
/// text). Formula questions now fall through to the LLM, which answers in
/// `$...$` LaTeX that MathResultView typesets natively.
///
/// The 40-word cap prevents runaway pasted text from clogging the matchers.
public enum LocalCommandPipeline {

    private static let maxWordCount = 40

    /// App bootstrap injects the shared `ToolRegistry` so Tier-1 matchers can
    /// dispatch their side-effects through the same tool path as LLM-driven
    /// calls (`executeDirectly` — no safety-gate prompt for local, user-trusted
    /// intents). `nil` before bootstrap; matchers fall back to their inline
    /// side-effect in that case.
    nonisolated(unsafe) public static var registry: ToolRegistry?

    /// Attempt to handle `prompt` locally. Returns a `LocalCommandHit` on
    /// success, nil to signal that the caller should fall through to the agent.
    public static func handle(prompt: String) async -> LocalCommandHit? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.lowercased()
        let wordCount = normalized.split(whereSeparator: { $0.isWhitespace }).count
        guard wordCount <= maxWordCount else { return nil }

        // Tier 1 — pattern matchers (cheap / specific first).
        if let hit = await TimerLocalMatcher.handle(normalized) { return hit }
        if let hit = await NoteLocalMatcher.handle(normalized) { return hit }
        if let hit = await DictionaryLocalMatcher.handle(normalized) { return hit }
        if let hit = await MusicLocalMatcher.handle(normalized) { return hit }
        if let hit = await WebNavigationLocalMatcher.handle(normalized) { return hit }

        // Tier 2 — SmartCalculator.
        if let result = SmartCalculator.evaluate(normalized) {
            return LocalCommandHit(
                matcherName: "smart_calculator",
                message: result,
                arguments: "query=\"\(normalized)\"",
                elapsed: 0
            )
        }

        return nil
    }
}
