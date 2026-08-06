import AppKit
import SwiftUI

// MARK: - ResultCardView

/// Two-line card announcing a finished background run. Typography mirrors
/// `WhisperCardView` / `MemoryCardView` — same size/weight tokens, same glassy
/// register. Tapping anywhere opens the command bar on the appended turn.
private struct ResultCardView: View {
    let title: String
    let detail: String
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.badge.checkmark")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.white.opacity(0.75))
            VStack(alignment: .leading, spacing: 2) {
                Text("Metamorphia · \(title)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 320, height: 60)
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Metamorphia finished a background task")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - ResultCardPresenter

/// The payload-carrying sibling of `MemoryCardPresenter`: a push-shaped
/// `present(title:body:onTap:)` for background results. Own `WhisperCardPanel`
/// instance (non-activating, never becomes key — physically cannot steal
/// focus), 10 s auto-dismiss, offset LEFT of center so it never overlaps the
/// proposal card (dead center) or the memory card (+20 right).
@MainActor
final class ResultCardPresenter {
    static let shared = ResultCardPresenter()

    private var panel: WhisperCardPanel?
    private var hostingView: NSHostingView<ResultCardView>?
    private var presentationGeneration: UInt64 = 0

    private init() {}

    func present(title: String, body: String, onTap: @escaping () -> Void) {
        presentationGeneration &+= 1
        let generation = presentationGeneration

        let view = ResultCardView(title: title, detail: body) { [weak self] in
            self?.hide()
            onTap()
        }
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 60)

        if panel == nil {
            panel = WhisperCardPanel()
        }
        panel?.contentView = hosting
        hostingView = hosting

        position()
        panel?.alphaValue = 0
        panel?.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel?.animator().alphaValue = 1
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, self.presentationGeneration == generation else { return }
            self.hide()
        }
    }

    private func hide() {
        guard let panel else { return }
        let generation = presentationGeneration
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            if self.presentationGeneration == generation {
                panel.orderOut(nil)
                self.hostingView = nil
            }
        })
    }

    private func position() {
        guard let panel, let screen = NSScreen.main else { return }
        let screenFrame = screen.frame
        let width: CGFloat = 320
        let height: CGFloat = 60
        // Mirror of MemoryCardPresenter's +20: sit left of center so all three
        // whisper surfaces can coexist without overlap.
        let originX = screenFrame.origin.x + (screenFrame.width - width) / 2 - 20
        let originY = screenFrame.origin.y + screenFrame.height - height - 48
        panel.setFrame(
            NSRect(x: originX, y: originY, width: width, height: height),
            display: true
        )
    }
}
