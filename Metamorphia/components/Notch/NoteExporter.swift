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
import UniformTypeIdentifiers

/// Save a note out of the notch as a Markdown, PDF or plain-text file.
/// Presents the app's standard LSUIElement save panel (activate, then modal),
/// writes, and reveals the result in Finder. Highlights survive: `==text==`
/// in Markdown, amber marker runs in the PDF.
@MainActor
enum NoteExporter {
    enum Format: String, CaseIterable, Identifiable {
        case markdown = "Markdown"
        case pdf = "PDF"
        case plainText = "Plain Text"

        var id: String { rawValue }

        var fileExtension: String {
            switch self {
            case .markdown: return "md"
            case .pdf: return "pdf"
            case .plainText: return "txt"
            }
        }

        var contentType: UTType {
            switch self {
            case .markdown: return UTType(filenameExtension: "md") ?? .plainText
            case .pdf: return .pdf
            case .plainText: return .plainText
            }
        }
    }

    @discardableResult
    static func export(_ note: NoteItem, as format: Format) -> Bool {
        let styled = note.getStyledText() ?? NSAttributedString(string: note.content)
        return export(title: note.title, styledContent: styled, colorIndex: note.colorIndex, as: format)
    }

    @discardableResult
    static func export(title: String, styledContent: NSAttributedString, colorIndex: Int, as format: Format) -> Bool {
        let panel = NSSavePanel()
        panel.title = "Export Note"
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = fileStem(title: title) + "." + format.fileExtension

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return false }

        let succeeded: Bool
        switch format {
        case .markdown:
            succeeded = (try? Data(markdown(title: title, styledContent: styledContent).utf8).write(to: url)) != nil
        case .plainText:
            succeeded = (try? Data(plainText(title: title, content: styledContent.string).utf8).write(to: url)) != nil
        case .pdf:
            succeeded = writePDF(title: title, styledContent: styledContent, colorIndex: colorIndex, to: url)
        }

        if succeeded {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSSound.beep()
        }
        return succeeded
    }

    // MARK: Conversions

    static func markdown(title: String, styledContent: NSAttributedString) -> String {
        // Re-ink first so every highlight run carries the identical marker color
        // and adjacent runs coalesce into one `==...==` span.
        let styled = StickyInk.inked(styledContent, font: .systemFont(ofSize: 13))
        var body = ""
        styled.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: styled.length)) { value, range, _ in
            let chunk = (styled.string as NSString).substring(with: range)
            if value == nil {
                body += chunk
            } else {
                // A highlight spanning newlines closes and reopens per line to
                // stay valid Markdown.
                body += chunk.components(separatedBy: "\n")
                    .map { $0.isEmpty ? $0 : "==\($0)==" }
                    .joined(separator: "\n")
            }
        }
        let heading = title.isEmpty ? "" : "# \(title)\n\n"
        let trailingNewline = body.isEmpty || body.hasSuffix("\n") ? "" : "\n"
        return heading + body + trailingNewline
    }

    static func plainText(title: String, content: String) -> String {
        title.isEmpty ? content : "\(title)\n\n\(content)"
    }

    // MARK: PDF

    /// Paginated PDF via the print system: bold title on a wash of the note's
    /// paper color, then the styled body with its highlights.
    private static func writePDF(title: String, styledContent: NSAttributedString, colorIndex: Int, to url: URL) -> Bool {
        let doc = NSMutableAttributedString()
        if !title.isEmpty {
            let paperIndex = (0..<NoteItem.paperColors.count).contains(colorIndex) ? colorIndex : 0
            let titleParagraph = NSMutableParagraphStyle()
            titleParagraph.paragraphSpacing = 16
            doc.append(NSAttributedString(string: title, attributes: [
                .font: NSFont.boldSystemFont(ofSize: 19),
                .foregroundColor: StickyInk.ink,
                .backgroundColor: NSColor(NoteItem.paperColors[paperIndex]),
                .paragraphStyle: titleParagraph
            ]))
            doc.append(NSAttributedString(string: "\n", attributes: [
                .font: NSFont.boldSystemFont(ofSize: 19),
                .paragraphStyle: titleParagraph
            ]))
        }
        doc.append(StickyInk.inked(styledContent, font: .systemFont(ofSize: 12)))

        let printInfo = NSPrintInfo()
        printInfo.topMargin = 56
        printInfo.bottomMargin = 56
        printInfo.leftMargin = 56
        printInfo.rightMargin = 56
        printInfo.horizontalPagination = .fit
        printInfo.verticalPagination = .automatic
        // Off, or the print system floats the text to the middle of the page
        // instead of starting at the top margin.
        printInfo.isVerticallyCentered = false
        printInfo.isHorizontallyCentered = false
        printInfo.jobDisposition = .save
        printInfo.dictionary().setValue(url, forKey: NSPrintInfo.AttributeKey.jobSavingURL.rawValue)

        let contentWidth = printInfo.paperSize.width - printInfo.leftMargin - printInfo.rightMargin
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: 100))
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.drawsBackground = false
        textView.textStorage?.setAttributedString(doc)
        if let layoutManager = textView.layoutManager, let container = textView.textContainer {
            layoutManager.ensureLayout(for: container)
            let height = layoutManager.usedRect(for: container).height
            textView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: max(height, 10))
        }

        let operation = NSPrintOperation(view: textView, printInfo: printInfo)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        return operation.run()
    }

    // MARK: Naming

    private static func fileStem(title: String) -> String {
        let cleaned = title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "Note" }
        return String(cleaned.prefix(60))
    }
}
