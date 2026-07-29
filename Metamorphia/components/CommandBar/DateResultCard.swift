/*
 * Metamorphia
 * T11 — DateResultCard
 *
 * Renders a compact date card below the result bubble when the agent's
 * terminal text matches a date pattern (<300 chars). Read-only; no haptics.
 */

import SwiftUI

struct DateResultCard: View {
    let result: DateResult

    var body: some View {
        // Two lines, hugging width, no icon or caption — the reply bubble
        // above already carries the message text, so the card only adds
        // what the bubble doesn't: the resolved date and its distance.
        VStack(alignment: .leading, spacing: 2) {
            Text(result.formattedDate)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)

            Text(result.relativeDescription)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.white.opacity(0.6))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
    }
}
