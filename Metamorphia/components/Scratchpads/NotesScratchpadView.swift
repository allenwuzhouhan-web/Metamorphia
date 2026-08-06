import SwiftUI
import AppKit
import Defaults

/// The floating sticky note — the torn-out notes panel drawn like a native
/// Stickies window: a darker same-hue strip on top (close box, pen tools,
/// export, paper menu) over pastel paper with ink text. The note persists
/// across launches, so it behaves like a sticky left stuck to your screen.
///
/// Same materials as the notch Notes tab: `StickyNoteTextView` for leveled
/// lists and the amber highlighter, `NoteExporter` for MD/PDF/TXT.
@MainActor public struct NotesScratchpadView: View {
    @AppStorage("metamorphiaScratchNote") private var text: String = ""
    /// RTF mirror of `text` carrying highlight runs; empty while unhighlighted.
    @AppStorage("metamorphiaScratchNoteRTF") private var styledData: Data = Data()
    @AppStorage("metamorphiaScratchNoteColor") private var colorIndex: Int = 0

    @StateObject private var controller = StickyNoteController()
    @State private var styleSaveTask: Task<Void, Never>?
    /// Guards against re-entering `autoComplete` from the edit it makes itself.
    @State private var isAutoCompleting = false

    private let onClose: () -> Void

    public init(onClose: @escaping () -> Void = {}) {
        self.onClose = onClose
    }

    private static let paperNames = ["Yellow", "Blue", "Pink", "Green", "Purple", "Orange"]

    private var paper: Color { paletteColor(NoteItem.paperColors) }
    private var strip: Color { paletteColor(NoteItem.stripColors) }

    private func paletteColor(_ palette: [Color]) -> Color {
        (0..<palette.count).contains(colorIndex) ? palette[colorIndex] : palette[0]
    }

    /// The saved highlight styling, honored only while it still matches the
    /// plain text (plain text wins after any divergence).
    private var initialStyled: NSAttributedString? {
        guard !styledData.isEmpty,
              let decoded = NSAttributedString(rtf: styledData, documentAttributes: nil),
              decoded.string == text else { return nil }
        return decoded
    }

    public var body: some View {
        VStack(spacing: 0) {
            stripBar
            paperBody
        }
        .background(paper)
        // Light paper inside a floating panel: native controls should render
        // for light surroundings.
        .environment(\.colorScheme, .light)
        .onChange(of: text) { _, newValue in autoComplete(newValue) }
        .onChange(of: controller.documentRevision) { _, _ in scheduleStyleSave() }
        .onAppear {
            // Converge any pre-sticky CRLF content so the RTF mirror can
            // round-trip (see String.newlineNormalized).
            if text != text.newlineNormalized {
                text = text.newlineNormalized
            }
        }
        .onDisappear {
            styleSaveTask?.cancel()
            styleSaveTask = nil
            persistStyle()
        }
    }

    // MARK: Strip

    private var stripBar: some View {
        HStack(spacing: 12) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(StickyInk.inkColor.opacity(0.55))
                    .frame(width: 14, height: 14)
                    .background(Circle().fill(StickyInk.inkColor.opacity(0.10)))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("w", modifiers: .command)
            .help("Close")
            .accessibilityLabel("Close Notes scratchpad")

            Spacer(minLength: 0)

            Button(action: controller.toggleOrderedList) {
                stripIcon("list.number", active: false)
            }
            .buttonStyle(.plain)
            .help("Numbered list")

            Button(action: controller.toggleHighlight) {
                stripIcon("highlighter", active: controller.highlightArmed)
            }
            .buttonStyle(.plain)
            .help("Highlight (⌘⇧H)")

            Menu {
                ForEach(NoteExporter.Format.allCases) { format in
                    Button(format.rawValue) { export(format) }
                }
            } label: {
                stripIcon("square.and.arrow.down", active: false)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Export note")

            Menu {
                Picker("Paper", selection: $colorIndex) {
                    ForEach(0..<NoteItem.paperColors.count, id: \.self) { index in
                        Text(Self.paperNames[index]).tag(index)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Copy", action: copy)
                    .disabled(text.isEmpty)
                Button("Clear", action: clear)
                    .disabled(text.isEmpty)
            } label: {
                Circle()
                    .fill(paper)
                    .overlay(Circle().strokeBorder(StickyInk.inkColor.opacity(0.35), lineWidth: 1))
                    .frame(width: 12, height: 12)
                    .padding(.vertical, 3)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Paper color, copy, clear")
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .frame(maxWidth: .infinity)
        .background(strip)
        .contentShape(Rectangle())
    }

    private func stripIcon(_ systemName: String, active: Bool) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(StickyInk.inkColor.opacity(active ? 1 : 0.6))
            .frame(width: 20, height: 18)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(StickyInk.inkColor.opacity(active ? 0.14 : 0))
            )
            .contentShape(Rectangle())
    }

    // MARK: Paper

    private var paperBody: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text("Jot a note… or type 100/5=")
                    .font(.system(size: 13))
                    .foregroundStyle(StickyInk.inkColor.opacity(0.35))
                    .padding(.top, 8)
                    .padding(.leading, 15)
                    .allowsHitTesting(false)
            }

            StickyNoteTextView(
                text: $text,
                initialStyledText: initialStyled,
                controller: controller,
                fontSize: 13,
                autofocus: true
            )
            .padding(.horizontal, 5)

            if !text.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Text(countLabel)
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(StickyInk.inkColor.opacity(0.4))
                            .padding(6)
                        Spacer()
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var countLabel: String {
        let words = text.split { $0 == " " || $0 == "\n" || $0 == "\t" }.count
        return words == 1 ? "1 word" : "\(words) words"
    }

    // MARK: Actions

    private func export(_ format: NoteExporter.Format) {
        let styled = controller.styledText() ?? NSAttributedString(string: text)
        NoteExporter.export(title: "", styledContent: styled, colorIndex: colorIndex, as: format)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
    }

    private func clear() {
        text = ""
        styledData = Data()
    }

    // MARK: Styled persistence

    private func scheduleStyleSave() {
        styleSaveTask?.cancel()
        styleSaveTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { persistStyle() }
        }
    }

    /// Mirror the buffer's highlights into the RTF blob; a plain buffer clears
    /// it. When the text view is already gone, the last mirror stands (the
    /// load-time equality check discards it if it went stale).
    private func persistStyle() {
        guard let styled = controller.styledText() else { return }
        if StickyInk.hasMarker(styled),
           let data = styled.rtf(
               from: NSRange(location: 0, length: styled.length),
               documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
           ) {
            styledData = data
        } else {
            styledData = Data()
        }
    }

    // MARK: Auto-math

    /// When the user finishes a line with "=", evaluate the expression before it and
    /// append the answer in place — "100/5=" becomes "100/5=20", "1km=" becomes
    /// "1km=1000 m". Lines that aren't math (most notes) are left exactly as typed.
    /// The answer goes through the text view (the caret sits right after the "="),
    /// so it is undoable and keeps styling intact.
    private func autoComplete(_ value: String) {
        guard !isAutoCompleting, value.hasSuffix("=") else { return }

        let lineStart = value.lastIndex(of: "\n").map { value.index(after: $0) } ?? value.startIndex
        let expression = String(value[lineStart...].dropLast()) // current line, minus the "="
        guard let answer = AutoMath.result(for: expression) else { return }

        isAutoCompleting = true
        controller.insertAtCaret(answer)
        DispatchQueue.main.async { isAutoCompleting = false }
    }
}
