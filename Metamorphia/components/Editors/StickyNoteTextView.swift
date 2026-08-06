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

import SwiftUI
import AppKit
import Defaults

extension String {
    /// RTF round-trips rewrite CRLF/CR as LF. Every editor buffer is kept
    /// LF-only so the sidecar-matches-content check stays truthful.
    var newlineNormalized: String {
        replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }
}

/// The sticky note's writing materials, shared by the editor, the notes list
/// and file export: pen ink that reads on every paper color, and the one
/// highlighter — amber, because classic highlighter yellow vanishes on yellow
/// paper.
enum StickyInk {
    static let ink = NSColor(red: 0.16, green: 0.15, blue: 0.12, alpha: 1)
    static let marker = NSColor(red: 1.0, green: 0.72, blue: 0.23, alpha: 1)

    static var inkColor: Color { Color(nsColor: ink) }

    /// Rebuild `styled` on top of uniform editor attributes, keeping only the
    /// highlight runs (re-inked to the current marker). This is what makes a
    /// loaded RTF sidecar immune to font/color drift from old app versions.
    static func inked(_ styled: NSAttributedString, font: NSFont) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let base: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: ink,
            .paragraphStyle: paragraph
        ]
        let result = NSMutableAttributedString(string: styled.string, attributes: base)
        styled.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: styled.length)) { value, range, _ in
            if value != nil {
                result.addAttribute(.backgroundColor, value: marker, range: range)
            }
        }
        return result
    }

    /// Whether any highlight survives in the text — decides if a note earns an
    /// RTF sidecar at all.
    static func hasMarker(_ styled: NSAttributedString) -> Bool {
        var found = false
        styled.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: styled.length)) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }
}

/// Pure list-marker logic, kept free of AppKit so it reads (and reasons) like
/// plain data. A "list line" is `<indent><marker><space><body>`, where the
/// marker is either a bullet (`- ` / `* `) or an ordered token whose *style* is
/// decided by nesting depth — decimal → lower-alpha → lower-roman, then it
/// cycles. That depth-drives-style rule is what makes `1.` → `a.` → `i.` feel
/// automatic and sidesteps the "is `i.` alpha or roman?" ambiguity.
enum SmartList {
    /// Spaces per nesting level. Markers are always generated as multiples of it,
    /// so `leadingSpaces / width` is a reliable depth.
    static let indentUnit = "    "
    static let indentWidth = 4
    /// Don't let Tab runaway indentation past a sane outline depth.
    static let maxDepth = 8

    enum OrderedStyle { case decimal, lowerAlpha, lowerRoman }

    enum Kind: Equatable {
        case bullet(glyph: String)
        case ordered(style: OrderedStyle, ordinal: Int)
    }

    struct Line {
        var depth: Int
        var kind: Kind
        /// Everything after the marker and its trailing space.
        var body: String
        /// UTF-16 length of `<indent><marker><space>` — used to build NSRanges.
        var prefixLength: Int
    }

    static func style(forDepth depth: Int) -> OrderedStyle {
        switch ((depth % 3) + 3) % 3 {
        case 0: return .decimal
        case 1: return .lowerAlpha
        default: return .lowerRoman
        }
    }

    /// Parse one raw line into a list `Line`, or `nil` when it isn't a list item.
    static func parse(_ line: String) -> Line? {
        let leadingSpaces = line.prefix { $0 == " " }.count
        let depth = leadingSpaces / indentWidth
        let afterIndent = String(line.dropFirst(leadingSpaces))

        // Bullet: "- " or "* "
        if afterIndent.hasPrefix("- ") || afterIndent.hasPrefix("* ") {
            let glyph = String(afterIndent.prefix(1))
            let body = String(afterIndent.dropFirst(2))
            let prefixLength = (line as NSString).length - (body as NSString).length
            return Line(depth: depth, kind: .bullet(glyph: glyph), body: body, prefixLength: prefixLength)
        }

        // Ordered: "<token>. " where token is digits / a letter / a roman numeral.
        guard let dotIndex = afterIndent.firstIndex(of: ".") else { return nil }
        let token = String(afterIndent[afterIndent.startIndex..<dotIndex])
        let afterDot = afterIndent[afterIndent.index(after: dotIndex)...]
        guard !token.isEmpty, afterDot.hasPrefix(" ") else { return nil }
        guard let (style, ordinal) = classify(token: token, depth: depth) else { return nil }

        let body = String(afterDot.dropFirst())
        let prefixLength = (line as NSString).length - (body as NSString).length
        return Line(depth: depth, kind: .ordered(style: style, ordinal: ordinal), body: body, prefixLength: prefixLength)
    }

    /// Classify an ordered token into (style, ordinal). Depth is a tiebreaker for
    /// the alpha-vs-roman overlap (a lone `i` is alpha at depth 1, roman at depth 2).
    private static func classify(token: String, depth: Int) -> (OrderedStyle, Int)? {
        if let n = Int(token), n > 0 { return (.decimal, n) }
        let lower = token.lowercased()
        let isRomanSet = !lower.isEmpty && lower.allSatisfy { "ivxlcdm".contains($0) }
        let isAlpha = lower.allSatisfy { $0.isLetter } && lower.count == 1

        if isRomanSet, style(forDepth: depth) == .lowerRoman, let r = romanToInt(lower) {
            return (.lowerRoman, r)
        }
        if isAlpha, let scalar = lower.unicodeScalars.first {
            return (.lowerAlpha, Int(scalar.value) - 96) // 'a' -> 1
        }
        if isRomanSet, let r = romanToInt(lower) { return (.lowerRoman, r) }
        return nil
    }

    /// Render an ordered marker (without indent) as `"<token>. "`.
    static func orderedMarker(style: OrderedStyle, ordinal: Int) -> String {
        let token: String
        switch style {
        case .decimal: token = "\(max(1, ordinal))"
        case .lowerAlpha: token = alpha(ordinal)
        case .lowerRoman: token = intToRoman(ordinal).lowercased()
        }
        return token + ". "
    }

    /// The full marker (with indent) that should *begin the next line* after `line`.
    static func continuationMarker(after line: Line) -> String {
        let indent = String(repeating: indentUnit, count: line.depth)
        switch line.kind {
        case .bullet(let glyph):
            return indent + glyph + " "
        case .ordered(let style, let ordinal):
            return indent + orderedMarker(style: style, ordinal: ordinal + 1)
        }
    }

    // MARK: Ordinal lookup for re-leveling

    /// The next ordinal for an ordered item newly placed at `depth`, by scanning
    /// previous lines for the nearest sibling at the same depth.
    static func nextOrdinal(forDepth depth: Int, aboveLineIndex index: Int, in lines: [String]) -> Int {
        var i = index - 1
        while i >= 0 {
            guard let parsed = parse(lines[i]) else {
                // A blank or non-list line only breaks the run when at/left of us.
                if lines[i].trimmingCharacters(in: .whitespaces).isEmpty { i -= 1; continue }
                break
            }
            if parsed.depth < depth { break }
            if parsed.depth == depth, case .ordered(_, let ordinal) = parsed.kind {
                return ordinal + 1
            }
            i -= 1
        }
        return 1
    }

    // MARK: Numeral helpers

    static func alpha(_ n: Int) -> String {
        var value = max(1, n)
        var result = ""
        while value > 0 {
            value -= 1
            let scalar = UnicodeScalar(97 + (value % 26))!
            result = String(Character(scalar)) + result
            value /= 26
        }
        return result
    }

    static func intToRoman(_ n: Int) -> String {
        guard n > 0 else { return "I" }
        let table: [(Int, String)] = [
            (1000, "M"), (900, "CM"), (500, "D"), (400, "CD"),
            (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
            (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")
        ]
        var value = n
        var result = ""
        for (amount, symbol) in table {
            while value >= amount { result += symbol; value -= amount }
        }
        return result
    }

    static func romanToInt(_ s: String) -> Int? {
        let values: [Character: Int] = ["i": 1, "v": 5, "x": 10, "l": 50, "c": 100, "d": 500, "m": 1000]
        let chars = Array(s.lowercased())
        var total = 0
        for (idx, ch) in chars.enumerated() {
            guard let v = values[ch] else { return nil }
            if idx + 1 < chars.count, let next = values[chars[idx + 1]], v < next {
                total -= v
            } else {
                total += v
            }
        }
        return total > 0 ? total : nil
    }
}

/// The handle the SwiftUI parent holds to observe the selection and drive the
/// pen: toggle the highlighter, toggle a numbered list, read the styled text
/// back out for saving and export.
@MainActor
final class StickyNoteController: ObservableObject {
    @Published var selectedText: String = ""
    /// True when the caret or selection touches highlighted text (or highlight
    /// typing is armed at the caret) — lights up the highlighter button.
    @Published var highlightArmed: Bool = false
    /// Bumped on every text-system edit, including attribute-only ones the
    /// plain-string mirror can't see (highlighting) — drives autosave.
    @Published fileprivate(set) var documentRevision = 0

    fileprivate weak var textView: NSTextView?

    /// Replace the current selection, keeping the result selected so a
    /// follow-up action can chain.
    func replaceSelection(with newText: String) {
        guard let tv = textView else { return }
        let replacement = newText.newlineNormalized
        let range = tv.selectedRange()
        guard tv.shouldChangeText(in: range, replacementString: replacement) else { return }
        tv.replaceCharacters(in: range, with: replacement)
        tv.didChangeText()
        tv.setSelectedRange(NSRange(location: range.location, length: (replacement as NSString).length))
    }

    /// Insert text at the caret (the notch intercepts Cmd+V before the text
    /// view sees it, so paste is routed back in here).
    func insertAtCaret(_ text: String) {
        guard let tv = textView else { return }
        tv.insertText(text.newlineNormalized, replacementRange: tv.selectedRange())
    }

    /// The full styled buffer, for autosave and export.
    func styledText() -> NSAttributedString? {
        guard let storage = textView?.textStorage else { return nil }
        return NSAttributedString(attributedString: storage)
    }

    /// Run the highlighter over the selection: fully-highlighted text loses its
    /// mark, anything else gains it. With no selection, arms/disarms highlight
    /// for subsequent typing.
    func toggleHighlight() {
        guard let tv = textView else { return }
        let range = tv.selectedRange()

        if range.length == 0 {
            var attrs = tv.typingAttributes
            if attrs[.backgroundColor] == nil {
                attrs[.backgroundColor] = StickyInk.marker
            } else {
                attrs.removeValue(forKey: .backgroundColor)
            }
            tv.typingAttributes = attrs
            refreshSelectionState()
            return
        }

        guard let storage = tv.textStorage else { return }
        var fullyHighlighted = true
        storage.enumerateAttribute(.backgroundColor, in: range) { value, _, stop in
            if value == nil {
                fullyHighlighted = false
                stop.pointee = true
            }
        }

        guard tv.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        if fullyHighlighted {
            storage.removeAttribute(.backgroundColor, range: range)
        } else {
            storage.addAttribute(.backgroundColor, value: StickyInk.marker, range: range)
        }
        storage.endEditing()
        tv.didChangeText()

        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        refreshSelectionState()
    }

    /// Toggle a numbered list over the selected lines (the caret's line when
    /// nothing is selected). If every nonempty line is already ordered, markers
    /// are stripped; otherwise every nonempty line is numbered 1., 2., … —
    /// bullets convert, indentation survives, and Tab keeps re-styling by depth
    /// afterwards. Marker edits touch only line prefixes, so highlights in the
    /// bodies survive.
    func toggleOrderedList() {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let ns = tv.string as NSString
        let selected = tv.selectedRange()
        let lineRange = ns.lineRange(for: selected)
        let block = ns.substring(with: lineRange)
        let endsWithNewline = block.hasSuffix("\n")
        var lines = block.components(separatedBy: "\n")
        if endsWithNewline { lines.removeLast() }

        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if nonEmpty.isEmpty {
            // Start a list at the caret; never consume a whitespace-only selection.
            tv.insertText(
                SmartList.orderedMarker(style: .decimal, ordinal: 1),
                replacementRange: NSRange(location: selected.location, length: 0)
            )
            return
        }

        let allOrdered = nonEmpty.allSatisfy { line in
            if let parsed = SmartList.parse(line), case .ordered = parsed.kind { return true }
            return false
        }

        // One prefix edit per nonempty line, positions computed against the
        // current text, applied back-to-front so earlier ranges stay valid.
        struct PrefixEdit {
            let range: NSRange
            let replacement: String
        }
        var edits: [PrefixEdit] = []
        var location = lineRange.location
        var ordinal = 1
        for line in lines {
            let lineLength = (line as NSString).length
            defer { location += lineLength + 1 } // +1 for the newline
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

            if allOrdered {
                guard let parsed = SmartList.parse(line) else { continue }
                let indent = String(repeating: SmartList.indentUnit, count: parsed.depth)
                edits.append(PrefixEdit(
                    range: NSRange(location: location, length: parsed.prefixLength),
                    replacement: indent
                ))
            } else if let parsed = SmartList.parse(line) {
                let indent = String(repeating: SmartList.indentUnit, count: parsed.depth)
                let marker = indent + SmartList.orderedMarker(style: .decimal, ordinal: ordinal)
                ordinal += 1
                edits.append(PrefixEdit(
                    range: NSRange(location: location, length: parsed.prefixLength),
                    replacement: marker
                ))
            } else {
                let leadingSpaces = line.prefix { $0 == " " }.count
                let marker = SmartList.orderedMarker(style: .decimal, ordinal: ordinal)
                ordinal += 1
                edits.append(PrefixEdit(
                    range: NSRange(location: location + leadingSpaces, length: 0),
                    replacement: marker
                ))
            }
        }
        guard !edits.isEmpty else { return }

        let ranges = edits.map { NSValue(range: $0.range) }
        let strings = edits.map { $0.replacement }
        guard tv.shouldChangeText(inRanges: ranges, replacementStrings: strings) else { return }

        // Markers must carry plain editor attributes, never a highlight
        // inherited from a neighboring run.
        var markerAttributes = tv.typingAttributes
        markerAttributes.removeValue(forKey: .backgroundColor)

        storage.beginEditing()
        for edit in edits.reversed() {
            storage.replaceCharacters(in: edit.range, with: edit.replacement)
            let inserted = NSRange(location: edit.range.location, length: (edit.replacement as NSString).length)
            if inserted.length > 0 {
                storage.setAttributes(markerAttributes, range: inserted)
            }
        }
        storage.endEditing()
        tv.didChangeText()

        // Keep the affected block selected (or the caret on its line) so the
        // toggle can be reversed with a second press.
        let delta = edits.reduce(0) { $0 + ($1.replacement as NSString).length - $1.range.length }
        let newLength = (tv.string as NSString).length
        if selected.length == 0 {
            let caret = min(max(lineRange.location, selected.location + delta), newLength)
            tv.setSelectedRange(NSRange(location: caret, length: 0))
        } else {
            let blockLength = max(0, min(lineRange.length + delta, newLength - lineRange.location))
            tv.setSelectedRange(NSRange(location: lineRange.location, length: blockLength))
        }

        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    fileprivate func refreshSelectionState() {
        guard let tv = textView else {
            if highlightArmed { highlightArmed = false }
            return
        }
        let range = tv.selectedRange()
        var armed = false
        if range.length == 0 {
            armed = tv.typingAttributes[.backgroundColor] != nil
        } else if let storage = tv.textStorage {
            storage.enumerateAttribute(.backgroundColor, in: range) { value, _, stop in
                if value != nil {
                    armed = true
                    stop.pointee = true
                }
            }
        }
        if highlightArmed != armed { highlightArmed = armed }
    }
}

/// An NSTextView that renders pen ink on sticky paper and whispers the next
/// list marker just below the caret line, so the outline structure previews
/// before you commit to it. Cmd+Shift+H runs the highlighter.
final class StickyNoteNSTextView: NSTextView {
    var onToggleHighlight: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "h" {
            onToggleHighlight?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawGhostMarker()
    }

    private func drawGhostMarker() {
        guard selectedRange().length == 0,
              let lm = layoutManager,
              let tc = textContainer,
              let font = self.font else { return }

        let ns = string as NSString
        let caret = selectedRange().location
        guard caret <= ns.length else { return }
        let lineRange = ns.lineRange(for: NSRange(location: caret, length: 0))
        // Only whisper below the document's LAST line — anywhere else the
        // ghost would overprint the next line's real text.
        guard NSMaxRange(lineRange) >= ns.length else { return }
        let lineText = ns.substring(with: lineRange).replacingOccurrences(of: "\n", with: "")
        guard let parsed = SmartList.parse(lineText), !parsed.body.isEmpty else { return }

        let ghost = SmartList.continuationMarker(after: parsed)
        let glyphRange = lm.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
        let lineRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        let origin = CGPoint(
            x: textContainerOrigin.x + lineRect.minX,
            y: textContainerOrigin.y + lineRect.maxY
        )
        // No room left below (a long, scrolled note): skip rather than clip.
        guard origin.y + ceil(lineRect.height) <= bounds.maxY else { return }
        let color = (textColor ?? StickyInk.ink).withAlphaComponent(0.30)
        (ghost as NSString).draw(at: origin, withAttributes: [
            .font: font,
            .foregroundColor: color
        ])
    }
}

/// A SwiftUI wrapper over `StickyNoteNSTextView` that turns the note field into
/// a leveled-list editor on paper: Enter continues and increments the marker,
/// an empty item exits the list, Tab / Shift-Tab change nesting depth (which
/// re-styles the marker `1.` → `a.` → `i.`), and highlight runs ride along as
/// rich text. `text` mirrors the plain string outward for autosave and search;
/// styled content flows through the controller.
struct StickyNoteTextView: NSViewRepresentable {
    @Binding var text: String
    /// Applied once when the editor is built (recreate the view via `.id` to
    /// load a different note).
    var initialStyledText: NSAttributedString? = nil
    var controller: StickyNoteController? = nil
    var fontSize: CGFloat = 13
    var textColor: NSColor = StickyInk.ink
    var isEditable: Bool = true
    var autofocus: Bool = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private var editorFont: NSFont { .systemFont(ofSize: fontSize) }

    private var baseAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return [
            .font: editorFont,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph
        ]
    }

    func makeNSView(context: Context) -> NSScrollView {
        // Build the scroll view + text view by hand so vertical scrolling is
        // wired correctly (the text view grows with content inside the clip view).
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let textView = StickyNoteNSTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.isRichText = true
        textView.isEditable = isEditable
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        // The notch window runs dark; the paper is light. Pin the text system
        // to light appearance so selection and the caret read on paper.
        textView.appearance = NSAppearance(named: .aqua)
        textView.font = editorFont
        textView.textColor = textColor
        textView.insertionPointColor = textColor
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor.systemBlue.withAlphaComponent(0.25)
        ]
        textView.textContainerInset = NSSize(width: 5, height: 8)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false

        if let styled = initialStyledText {
            textView.textStorage?.setAttributedString(StickyInk.inked(styled, font: editorFont))
        } else {
            textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: baseAttributes))
        }
        context.coordinator.lastEmitted = textView.string

        // Vertical growth: the text view is unbounded in height and tracks the
        // scroll view's width, so long notes scroll instead of clipping.
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        textView.typingAttributes = baseAttributes

        scrollView.documentView = textView

        controller?.textView = textView
        textView.onToggleHighlight = { [weak controller] in
            controller?.toggleHighlight()
        }

        // The text view must always fill the clip view, or the paper below a
        // short note is dead to clicks. minSize is the floor the text system
        // respects; keep it pinned to the clip height.
        scrollView.contentView.postsFrameChangedNotifications = true
        context.coordinator.clipFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak scrollView] _ in
            MainActor.assumeIsolated {
                guard let scrollView else { return }
                StickyNoteTextView.fillClipHeight(of: scrollView)
            }
        }

        let controller = self.controller
        Task { @MainActor [weak scrollView] in
            controller?.selectedText = ""
            controller?.refreshSelectionState()
            if let scrollView {
                StickyNoteTextView.fillClipHeight(of: scrollView)
            }
        }

        if autofocus {
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
        return scrollView
    }

    @MainActor
    fileprivate static func fillClipHeight(of scrollView: NSScrollView) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        let clipHeight = scrollView.contentSize.height
        guard clipHeight > 0 else { return }
        textView.minSize = NSSize(width: 0, height: clipHeight)
        if textView.frame.height < clipHeight {
            textView.setFrameSize(NSSize(width: textView.frame.width, height: clipHeight))
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        if let observer = coordinator.clipFrameObserver {
            NotificationCenter.default.removeObserver(observer)
            coordinator.clipFrameObserver = nil
        }
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        // The text view is the source of truth while the user types; only an
        // external reset of the binding (not our own echo) replaces the buffer.
        if textView.string != text, text != context.coordinator.lastEmitted {
            let selected = textView.selectedRange()
            textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: baseAttributes))
            context.coordinator.lastEmitted = text
            let clamped = min(selected.location, (text as NSString).length)
            textView.setSelectedRange(NSRange(location: clamped, length: 0))
        }
        if controller?.textView !== textView { controller?.textView = textView }
    }

    // MARK: Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        fileprivate var parent: StickyNoteTextView
        /// The last plain string this coordinator pushed into the binding —
        /// distinguishes our own echo from an external reset in updateNSView.
        fileprivate var lastEmitted: String = ""
        fileprivate var clipFrameObserver: NSObjectProtocol?

        init(_ parent: StickyNoteTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            lastEmitted = textView.string
            parent.text = textView.string
            // Attribute-only edits (highlighting) leave the string identical;
            // the revision is what lets autosave see them.
            parent.controller?.documentRevision += 1
            textView.needsDisplay = true // refresh the ghost marker
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if let controller = parent.controller {
                let range = textView.selectedRange()
                controller.selectedText = (textView.string as NSString).substring(with: range)
                controller.refreshSelectionState()
            }
            textView.needsDisplay = true
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                return handleNewline(textView)
            case #selector(NSResponder.insertTab(_:)):
                return handleIndent(textView, delta: +1)
            case #selector(NSResponder.insertBacktab(_:)):
                return handleIndent(textView, delta: -1)
            default:
                return false
            }
        }

        // MARK: List behavior

        private func handleNewline(_ textView: NSTextView) -> Bool {
            let selected = textView.selectedRange()
            guard selected.length == 0 else { return false }

            let ns = textView.string as NSString
            let lineRange = ns.lineRange(for: NSRange(location: selected.location, length: 0))
            let lineText = ns.substring(with: lineRange).replacingOccurrences(of: "\n", with: "")
            guard let parsed = SmartList.parse(lineText) else { return false }

            if parsed.body.isEmpty {
                // Empty item + Enter exits the list: drop the marker, leave a blank line.
                let markerRange = NSRange(location: lineRange.location, length: parsed.prefixLength)
                guard textView.shouldChangeText(in: markerRange, replacementString: "") else { return true }
                textView.replaceCharacters(in: markerRange, with: "")
                textView.didChangeText()
                return true
            }

            // Continue the list on the next line with the incremented marker.
            // The marker (and typing after it) never inherits the highlighter.
            var attrs = textView.typingAttributes
            attrs.removeValue(forKey: .backgroundColor)
            textView.typingAttributes = attrs
            let insertion = "\n" + SmartList.continuationMarker(after: parsed)
            textView.insertText(insertion, replacementRange: selected)
            if Defaults[.enableHaptics] {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
            return true
        }

        private func handleIndent(_ textView: NSTextView, delta: Int) -> Bool {
            let selected = textView.selectedRange()
            let ns = textView.string as NSString
            let lineRange = ns.lineRange(for: NSRange(location: selected.location, length: 0))
            let lineText = ns.substring(with: lineRange).replacingOccurrences(of: "\n", with: "")
            guard let parsed = SmartList.parse(lineText) else { return false }

            let newDepth = max(0, min(SmartList.maxDepth, parsed.depth + delta))
            if newDepth == parsed.depth { return true }

            let indent = String(repeating: SmartList.indentUnit, count: newDepth)
            let newMarker: String
            switch parsed.kind {
            case .bullet(let glyph):
                newMarker = indent + glyph + " "
            case .ordered:
                let lines = textView.string.components(separatedBy: "\n")
                let lineIndex = lineIndexOfCaret(in: ns, lineStart: lineRange.location)
                let style = SmartList.style(forDepth: newDepth)
                let ordinal = SmartList.nextOrdinal(forDepth: newDepth, aboveLineIndex: lineIndex, in: lines)
                newMarker = indent + SmartList.orderedMarker(style: style, ordinal: ordinal)
            }

            let oldPrefixRange = NSRange(location: lineRange.location, length: parsed.prefixLength)
            guard textView.shouldChangeText(in: oldPrefixRange, replacementString: newMarker) else { return true }
            textView.replaceCharacters(in: oldPrefixRange, with: newMarker)
            textView.didChangeText()

            // Keep the caret in the body where it was, shifted by the marker delta.
            let deltaLen = (newMarker as NSString).length - parsed.prefixLength
            let newCaret = max(lineRange.location, selected.location + deltaLen)
            textView.setSelectedRange(NSRange(location: newCaret, length: 0))
            if Defaults[.enableHaptics] {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            return true
        }

        /// Which element of the "\n"-split lines the caret sits on.
        private func lineIndexOfCaret(in ns: NSString, lineStart: Int) -> Int {
            guard lineStart > 0 else { return 0 }
            return ns.substring(to: lineStart).components(separatedBy: "\n").count - 1
        }
    }
}
