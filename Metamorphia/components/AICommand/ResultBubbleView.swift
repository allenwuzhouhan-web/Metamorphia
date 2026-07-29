import SwiftUI
import AppKit
import MetamorphiaAgentKit

/// A finished agent reply, rendered as a received chat bubble: text on a
/// gray fill that hugs its content, Messages-style. No visible chrome —
/// the old action column (dismiss / trace / read-aloud / copy / export)
/// lives on as a right-click menu so the bubble shows nothing but the
/// reply. Markdown, LaTeX typesetting, and the math-aware serif fallback
/// are kept.
struct ResultBubbleView: View {
    let message: String
    let trace: AgentTrace?
    let isLive: Bool
    let isResearchResult: Bool
    /// True for document-review turns: their deliverable is the user's
    /// ORIGINAL document, so offering to export the findings as a new
    /// .docx invites exactly the "audit made a second file" confusion.
    let suppressDocumentExport: Bool
    let onClear: () -> Void
    let onOpenAsDocument: () -> Void

    @State private var isSpeaking = false
    @State private var showTraceSheet = false

    /// Shared so repeated open/close of the bubble doesn't leak voices.
    private static let synthesizer = NSSpeechSynthesizer()

    init(
        message: String,
        trace: AgentTrace? = nil,
        isLive: Bool = true,
        isResearchResult: Bool = false,
        suppressDocumentExport: Bool = false,
        onClear: @escaping () -> Void,
        onOpenAsDocument: @escaping () -> Void = {}
    ) {
        self.message = message
        self.trace = trace
        self.isLive = isLive
        self.isResearchResult = isResearchResult
        self.suppressDocumentExport = suppressDocumentExport
        self.onClear = onClear
        self.onOpenAsDocument = onOpenAsDocument
    }

    /// Long-form answers and any research-mode turn earn the
    /// "open as Word doc" menu item. Threshold intentionally forgiving —
    /// once a paragraph spills past the visible notch area, exporting is
    /// faster than scrolling.
    private var showOpenAsDocument: Bool {
        !suppressDocumentExport && (isResearchResult || message.count >= 900)
    }

    var body: some View {
        ResultMessageBody(message: message)
            .equatable()
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.16))
        )
        .contextMenu {
            Button("Copy") { copyToClipboard(message) }
            Button(isSpeaking ? "Stop Reading" : "Read Aloud") { toggleSpeech(message) }
            if showOpenAsDocument {
                Button("Open as Word Document") { onOpenAsDocument() }
            }
            if trace != nil {
                Button("View Execution Trace") { showTraceSheet = true }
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
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
        }
        .onDisappear {
            stopSpeech()
        }
    }

    // MARK: - Actions

    private func toggleSpeech(_ text: String) {
        if isSpeaking {
            stopSpeech()
        } else {
            let plain = text
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "##", with: "")
                .replacingOccurrences(of: "`",  with: "")
                .replacingOccurrences(of: "*",  with: "")
                .replacingOccurrences(of: "_",  with: "")
            Self.synthesizer.startSpeaking(plain)
            isSpeaking = true
            // Poll for completion so the menu label flips back.
            Task {
                while Self.synthesizer.isSpeaking {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                await MainActor.run { isSpeaking = false }
            }
        }
    }

    private func stopSpeech() {
        Self.synthesizer.stopSpeaking()
        isSpeaking = false
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The rendered message text, isolated behind `.equatable()` so the math
/// scan and AttributedString markdown parse run only when the message
/// actually changes — not on every conversation republish while a later
/// turn streams (per-tick re-parses of every visible bubble were part of
/// the send-lag bug).
private struct ResultMessageBody: View, Equatable {
    let message: String

    static func == (lhs: ResultMessageBody, rhs: ResultMessageBody) -> Bool {
        lhs.message == rhs.message
    }

    /// Detects responses containing Unicode math symbols for serif font
    /// rendering. Same character set as Executer.
    private var isMathHeavy: Bool {
        let mathChars: Set<Character> = ["∫", "∑", "√", "θ", "π", "∞", "±", "≤", "≥", "≠", "²", "³",
                                          "λ", "Δ", "Σ", "Ω", "α", "β", "γ", "ε", "μ", "σ", "ω", "φ",
                                          "ℏ", "∂", "∇", "→", "⊥", "∈", "⊂", "∪", "∩", "ⁿ", "ₙ"]
        return message.contains(where: { mathChars.contains($0) })
    }

    /// True when the response contains real LaTeX math spans worth typesetting.
    /// A display span (`$$…$$`, `\[…\]`) always qualifies. An inline `$…$` span
    /// qualifies only when its body actually looks like math — so prose like
    /// "$5 to $10" (currency) keeps the plain markdown path instead of rendering
    /// as garbled math.
    private var hasRenderableMath: Bool {
        MathSpanScanner.split(message).contains {
            switch $0 {
            case .text:
                return false
            case .display:
                return true
            case .inline(let body):
                return MathSpanScanner.looksLikeMath(body)
            }
        }
    }

    /// One rendered line. Parsing the WHOLE message as markdown collapses
    /// every newline into a space (numbered lists ran together into one
    /// unreadable paragraph) — so structure is handled here and only inline
    /// spans are handed to the markdown parser, one line at a time.
    private struct Line: Identifiable {
        let id: Int
        let text: String
        let bullet: String?
        let isHeading: Bool
        let isBlank: Bool
    }

    private var lines: [Line] {
        message.components(separatedBy: .newlines).enumerated().map { index, raw in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                return Line(id: index, text: "", bullet: nil, isHeading: false, isBlank: true)
            }
            // Headings: strip the hashes, render bold instead.
            if trimmed.hasPrefix("#") {
                let body = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                return Line(id: index, text: body, bullet: nil, isHeading: true, isBlank: false)
            }
            // "- " / "* " bullets and "1. " ordered items keep their marker in
            // a fixed-width gutter so wrapped lines stay aligned.
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                return Line(id: index, text: String(trimmed.dropFirst(2)),
                            bullet: "•", isHeading: false, isBlank: false)
            }
            if let dot = trimmed.firstIndex(of: "."),
               trimmed.distance(from: trimmed.startIndex, to: dot) <= 2,
               trimmed[trimmed.startIndex..<dot].allSatisfy(\.isNumber),
               trimmed.index(after: dot) < trimmed.endIndex,
               trimmed[trimmed.index(after: dot)] == " " {
                let marker = String(trimmed[trimmed.startIndex...dot])
                let body = String(trimmed[trimmed.index(dot, offsetBy: 2)...])
                return Line(id: index, text: body, bullet: marker, isHeading: false, isBlank: false)
            }
            return Line(id: index, text: trimmed, bullet: nil, isHeading: false, isBlank: false)
        }
    }

    /// The whole reply as ONE AttributedString: line structure preserved via
    /// real newlines, inline markdown applied per line (parsing the message
    /// whole collapses every newline into a space), links reduced to their
    /// label so a `file:///…` path can't blow out the bubble width.
    ///
    /// Deliberately a single `Text`. An earlier version stacked one Text per
    /// line inside HStacks; with `.textSelection(.enabled)` that deep,
    /// selectable hierarchy tripped a main-actor isolation assertion inside
    /// SwiftUI's text-interaction accessibility path and crashed the app on
    /// render. One text view is also cheaper and selects as one block.
    private var attributed: AttributedString {
        var out = AttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 { out.append(AttributedString("\n")) }
            guard !line.isBlank else { continue }

            if let bullet = line.bullet {
                var marker = AttributedString(bullet + "  ")
                marker.foregroundColor = .white.opacity(0.55)
                out.append(marker)
            }

            var body = (try? AttributedString(
                markdown: line.text,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )) ?? AttributedString(line.text)
            if line.isHeading {
                body.font = .system(size: 13, weight: .semibold)
            }
            out.append(body)
        }
        return out
    }

    var body: some View {
        Group {
            if hasRenderableMath {
                // Typeset LaTeX inline (prose reflows; math rides the baseline).
                MathResultView(message, fontSize: 13, textColor: .white.opacity(0.92))
            } else {
                Text(attributed)
            }
        }
        .font(.system(size: 13, weight: .regular,
                      design: isMathHeavy ? .serif : .default))
        .foregroundStyle(.white.opacity(0.92))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}
