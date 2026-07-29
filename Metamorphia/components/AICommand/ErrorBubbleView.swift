import SwiftUI
import AppKit
import MetamorphiaAgentKit

/// Error-variant chat bubble. Same shape as the reply bubble but on a
/// muted red fill so a failure reads at a glance. No visible chrome —
/// copy, error details, and clear live in the right-click menu.
struct ErrorBubbleView: View {
    let message: String
    let trace: AgentTrace?
    let isLive: Bool
    let onClear: () -> Void

    @State private var showTraceSheet = false

    init(
        message: String,
        trace: AgentTrace? = nil,
        isLive: Bool = true,
        onClear: @escaping () -> Void
    ) {
        self.message = message
        self.trace = trace
        self.isLive = isLive
        self.onClear = onClear
    }

    var body: some View {
        Text(message)
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(.white.opacity(0.92))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.red.opacity(0.22))
            )
            .contextMenu {
                Button("Copy") { copyToClipboard(message) }
                if trace != nil {
                    Button("View Error Details") { showTraceSheet = true }
                }
                Divider()
                Button("Clear Conversation") { onClear() }
            }
            .sheet(isPresented: $showTraceSheet) {
                if let trace {
                    AgentTraceCard(trace: trace, onDismiss: { showTraceSheet = false })
                }
            }
            .onAppear {
                if isLive {
                    // Distinct haptic so sighted + feel-only users can tell the two
                    // terminal states apart without reading the bubble color.
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
