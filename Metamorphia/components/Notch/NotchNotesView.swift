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
import Defaults
import AppKit
import ImageIO

/// Decodes note/clipboard PNG attachments into small, downsampled thumbnails once and
/// keeps them in a bounded in-memory cache. Rows read from this instead of re-reading the
/// full-resolution PNG off disk and re-decoding it on every SwiftUI body pass.
enum NoteImageThumbnails {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    /// Returns a cached thumbnail for the file if one has already been decoded, otherwise nil.
    static func cachedThumbnail(fileName: String, maxPixelSize: Int) -> NSImage? {
        cache.object(forKey: key(fileName: fileName, maxPixelSize: maxPixelSize))
    }

    /// Decodes (off the main thread) and caches a downsampled thumbnail for the file at `fileURL`.
    /// `pointSize` is the displayed size in points; the decode is sized to the backing scale.
    static func thumbnail(fileURL: URL, fileName: String, pointSize: CGFloat) async -> NSImage? {
        let scale = await MainActor.run { NSScreen.main?.backingScaleFactor ?? 2.0 }
        let maxPixelSize = Int((pointSize * scale).rounded())

        if let cached = cachedThumbnail(fileName: fileName, maxPixelSize: maxPixelSize) {
            return cached
        }

        let cacheKey = key(fileName: fileName, maxPixelSize: maxPixelSize)
        let decoded = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            NoteImageThumbnails.decodeThumbnail(at: fileURL, maxPixelSize: maxPixelSize)
        }.value

        if let decoded {
            cache.setObject(decoded, forKey: cacheKey)
        }
        return decoded
    }

    private static func key(fileName: String, maxPixelSize: Int) -> NSString {
        "\(fileName)_\(maxPixelSize)" as NSString
    }

    private static func decodeThumbnail(at fileURL: URL, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

struct NotchNotesView: View {
    @EnvironmentObject var vm: MetamorphiaViewModel
    @ObservedObject var coordinator = MetamorphiaViewCoordinator.shared
    @FocusState private var isFocused: Bool
    @Default(.savedNotes) var savedNotes
    @Default(.clipboardDisplayMode) var clipboardDisplayMode
    @Default(.enableClipboardManager) var enableClipboardManager
    
    @State private var selectedNoteId: UUID?
    @State private var isEditingNewNote = false
    
    // Editor State
    @State private var editorTitle: String = ""
    @State private var editorContent: String = ""
    @State private var editorImageData: Data? = nil
    @State private var editorColorIndex: Int = 0
    @State private var editorNoteId: UUID?
    /// Styled body loaded from the note's RTF sidecar; nil for plain notes.
    @State private var editorStyledText: NSAttributedString?
    @State private var autoSaveTask: Task<Void, Never>?
    @StateObject private var stickyController = StickyNoteController()
    @State private var exportSuppressionToken = UUID()
    /// Menus (strip export/paper menus, card context menus) track outside the
    /// notch's hover area; without suppression the notch closes under them.
    @State private var menuSuppressionToken = UUID()
    @State private var menuTrackingObservers: [NSObjectProtocol] = []

    @Default(.enableNotes) var enableNotes
    
    var showSplitView: Bool {
        return enableClipboardManager && clipboardDisplayMode == .separateTab
    }

    var body: some View {
        HStack(spacing: 0) {
            if showSplitView {
                NotchClipboardList()
                    .frame(maxWidth: .infinity)
                
                if enableNotes {
                    Divider()
                        .background(Color.white.opacity(0.15))
                }
            }
            
            if enableNotes {
                ZStack {
                    if isEditingNewNote || selectedNoteId != nil {
                        NoteEditorView(
                            title: $editorTitle,
                            content: $editorContent,
                            imageData: $editorImageData,
                            colorIndex: $editorColorIndex,
                            styledText: editorStyledText,
                            controller: stickyController,
                            onSave: saveNote,
                            onCancel: cancelEdit,
                            onExport: exportEditorNote,
                            isNew: isEditingNewNote
                        )
                        .id(editorNoteId)
                        .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .trailing)))
                    } else {
                        NoteListView(
                            notes: savedNotes,
                            onSelect: selectNote,
                            onCreate: createNote,
                            onDelete: deleteNote,
                            onDeleteItem: deleteNoteItem,
                            onClearAll: clearAllNotes,
                            onTogglePin: togglePin,
                            onCreateFromClipboard: createNoteFromClipboard,
                            onExport: exportSavedNote
                        )
                        .transition(.asymmetric(insertion: .move(edge: .leading), removal: .move(edge: .leading)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped() // Prevent overflow during transition
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: isEditingNewNote)
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: selectedNoteId)
                .overlay {
                    // Hidden button for Cmd+V paste listener
                    Button("") {
                        handlePaste()
                    }
                    .keyboardShortcut("v", modifiers: .command)
                    .opacity(0)
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .onAppear {
            updateLayoutState()

            guard menuTrackingObservers.isEmpty else { return }
            let viewModel = vm
            let token = menuSuppressionToken
            let began = NotificationCenter.default.addObserver(
                forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { viewModel.setAutoCloseSuppression(true, token: token) }
            }
            let ended = NotificationCenter.default.addObserver(
                forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { viewModel.setAutoCloseSuppression(false, token: token) }
            }
            menuTrackingObservers = [began, ended]
        }
        .onDisappear {
            if isEditingNewNote || selectedNoteId != nil {
                persistNote()
            }
            coordinator.notesLayoutState = .list

            for observer in menuTrackingObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            menuTrackingObservers = []
            vm.setAutoCloseSuppression(false, token: menuSuppressionToken)
        }
        .onChange(of: isEditingNewNote) { _, _ in
            updateLayoutState()
        }
        .onChange(of: selectedNoteId) { _, _ in
            updateLayoutState()
        }
        .onChange(of: enableClipboardManager) { _, _ in
            updateLayoutState()
        }
        .onChange(of: clipboardDisplayMode) { _, _ in
            updateLayoutState()
        }
        .onChange(of: enableNotes) { _, _ in
            updateLayoutState()
        }
        .onChange(of: editorContent) { _, _ in
            scheduleAutoSave()
        }
        .onChange(of: editorTitle) { _, _ in
            scheduleAutoSave()
        }
        .onChange(of: editorColorIndex) { _, _ in
            scheduleAutoSave()
        }
        .onChange(of: editorImageData) { _, _ in
            scheduleAutoSave()
        }
        .onChange(of: stickyController.documentRevision) { _, _ in
            // Attribute-only edits (highlighting) don't move the plain-text
            // mirror; the revision counter is how they reach autosave.
            scheduleAutoSave()
        }
    }
    
    // MARK: - Actions
    
    private func handlePaste() {
        // A focused text field (title, search) owns its own paste — the hidden
        // interceptor otherwise swallows Cmd+V window-wide and text would land
        // in the note body instead.
        if let fieldEditor = NSApp.keyWindow?.firstResponder as? NSTextView, fieldEditor.isFieldEditor {
            fieldEditor.paste(nil)
            return
        }

        let pasteboard = NSPasteboard.general

        // Check for file URLs first (higher quality source than icons)
        if let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            let imageExtensions = ["jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "heic", "heif"]
            if let firstImageURL = fileURLs.first(where: { imageExtensions.contains($0.pathExtension.lowercased()) }),
               let imageData = try? Data(contentsOf: firstImageURL) {
                updateImageData(imageData)
                return
            }
        }
        
        // Then direct image data
        if let tiffData = pasteboard.data(forType: .tiff) {
            updateImageData(tiffData)
            return
        } else if let pngData = pasteboard.data(forType: .png) {
            updateImageData(pngData)
            return
        }
        
        // Handle text paste
        if let text = pasteboard.string(forType: .string) {
            if isEditingNewNote || selectedNoteId != nil {
                // In editor: we intercepted the shortcut, so hand the text to the
                // text view — it lands at the caret and keeps styling intact.
                stickyController.insertAtCaret(text)
            } else {
                // Not in editor: create a new note with the pasted text
                createNoteWithContent(text)
            }
        }
    }

    private func updateImageData(_ data: Data) {
        withAnimation {
            if isEditingNewNote || selectedNoteId != nil {
                editorImageData = data
            } else {
                // If not editing, create a new note with this image
                editorTitle = ""
                editorContent = ""
                editorImageData = data
                editorColorIndex = 0
                editorStyledText = nil
                editorNoteId = UUID()
                isEditingNewNote = true
            }
        }
    }

    private func createNoteWithContent(_ content: String) {
        editorTitle = ""
        editorContent = content
        editorImageData = nil
        editorColorIndex = 0
        editorStyledText = nil
        editorNoteId = UUID()
        isEditingNewNote = true
    }

    private func createNote() {
        editorTitle = ""
        editorContent = ""
        editorImageData = nil
        editorColorIndex = 0 // Default Yellow
        editorStyledText = nil
        editorNoteId = UUID()
        isEditingNewNote = true
    }

    private func selectNote(_ note: NoteItem) {
        editorTitle = note.title
        editorStyledText = note.getStyledText() // Highlights from the RTF sidecar
        // Keep the plain mirror identical to what the editor shows — a sidecar
        // can be newline-normalized relative to the stored content.
        editorContent = editorStyledText?.string ?? note.content
        editorImageData = note.getImageData() // Load from disk
        editorColorIndex = note.colorIndex
        editorNoteId = note.id
        selectedNoteId = note.id
        isEditingNewNote = false
    }
    
    private func persistNote() {
        guard let id = editorNoteId else { return }

        let isExistingNote = savedNotes.contains(where: { $0.id == id })
        if !isExistingNote && editorTitle.isEmpty && editorContent.isEmpty && editorImageData == nil {
            return
        }

        var notes = savedNotes
        let now = Date()

        var fileName: String? = nil
        if let data = editorImageData {
            let name = "note_image_\(id.uuidString).png"
            let fileURL = NoteItem.noteImageDataDirectory.appendingPathComponent(name)
            try? data.write(to: fileURL)
            fileName = name
        }

        let rtfFileName = persistStyledSidecar(id: id, existing: notes.first(where: { $0.id == id }))

        if let index = notes.firstIndex(where: { $0.id == id }) {
            // Update
            if let oldFileName = notes[index].imageFileName, oldFileName != fileName {
                let oldFileURL = NoteItem.noteImageDataDirectory.appendingPathComponent(oldFileName)
                try? FileManager.default.removeItem(at: oldFileURL)
            }

            // Same fallback as the create path, or autosave would flip an
            // untitled note between "Untitled Note" and "".
            notes[index].title = editorTitle.isEmpty ? "Untitled Note" : editorTitle
            notes[index].content = editorContent
            notes[index].imageFileName = fileName
            notes[index].colorIndex = editorColorIndex
            notes[index].rtfFileName = rtfFileName
        } else {
            // Create
            let newNote = NoteItem(
                id: id,
                title: editorTitle.isEmpty ? "Untitled Note" : editorTitle,
                content: editorContent,
                creationDate: now,
                colorIndex: editorColorIndex,
                isPinned: false,
                imageFileName: fileName,
                rtfFileName: rtfFileName
            )
            notes.insert(newNote, at: 0)
        }

        savedNotes = notes
    }

    /// Write (or drop) the RTF sidecar carrying the note's highlights. A note
    /// only keeps a sidecar while it actually has highlighted text. When the
    /// live text view is already gone, an unchanged body keeps its old sidecar.
    private func persistStyledSidecar(id: UUID, existing: NoteItem?) -> String? {
        let name = "note_rtf_\(id.uuidString).rtf"
        let fileURL = NoteItem.noteImageDataDirectory.appendingPathComponent(name)

        guard let styled = stickyController.styledText(), styled.string == editorContent else {
            if let existing, existing.content == editorContent {
                return existing.rtfFileName
            }
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }

        if StickyInk.hasMarker(styled),
           let data = styled.rtf(
               from: NSRange(location: 0, length: styled.length),
               documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
           ) {
            try? data.write(to: fileURL)
            return name
        }
        try? FileManager.default.removeItem(at: fileURL)
        return nil
    }

    // MARK: - Export

    /// Export the note currently open in the editor, unsaved edits included.
    private func exportEditorNote(as format: NoteExporter.Format) {
        let styled = stickyController.styledText() ?? NSAttributedString(string: editorContent)
        // The export panel steals key from the notch — hold it open while modal.
        vm.setAutoCloseSuppression(true, token: exportSuppressionToken)
        NoteExporter.export(title: editorTitle, styledContent: styled, colorIndex: editorColorIndex, as: format)
        vm.setAutoCloseSuppression(false, token: exportSuppressionToken)
    }

    private func exportSavedNote(_ note: NoteItem, as format: NoteExporter.Format) {
        vm.setAutoCloseSuppression(true, token: exportSuppressionToken)
        NoteExporter.export(note, as: format)
        vm.setAutoCloseSuppression(false, token: exportSuppressionToken)
    }

    private func scheduleAutoSave() {
        guard isEditingNewNote || selectedNoteId != nil else { return }

        autoSaveTask?.cancel()
        autoSaveTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                persistNote()
            }
        }
    }

    private func saveNote() {
        persistNote()
        closeEditor()
    }
    
    private func createNoteFromClipboard() {
        let pasteboard = NSPasteboard.general
        
        // Priority 1: Check for real image files (highest quality)
        if let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            let imageExtensions = ["jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "heic", "heif"]
            if let firstImageURL = fileURLs.first(where: { imageExtensions.contains($0.pathExtension.lowercased()) }),
               let imageData = try? Data(contentsOf: firstImageURL) {
                createNoteWithContent("")
                editorImageData = imageData
                return
            }
        }
        
        // Priority 2: Direct image data
        if let tiffData = pasteboard.data(forType: .tiff) {
            createNoteWithContent("")
            editorImageData = tiffData
            return
        } else if let pngData = pasteboard.data(forType: .png) {
            createNoteWithContent("")
            editorImageData = pngData
            return
        }
        
        if let text = pasteboard.string(forType: .string) {
            createNoteWithContent(text)
        }
    }
    
    private func deleteNote(_ indexSet: IndexSet) {
        var notes = savedNotes
        for index in indexSet {
            if index < notes.count {
                notes[index].removeSidecarFiles()
            }
        }
        notes.remove(atOffsets: indexSet)
        savedNotes = notes
    }

    private func deleteNoteItem(_ note: NoteItem) {
        var notes = savedNotes
        if let index = notes.firstIndex(where: { $0.id == note.id }) {
            notes[index].removeSidecarFiles()
            notes.remove(at: index)
            savedNotes = notes
        }
    }

    private func clearAllNotes() {
        for note in savedNotes {
            note.removeSidecarFiles()
        }
        savedNotes.removeAll()
    }

    private func cancelEdit() {
        persistNote()
        closeEditor()
    }
    
    private func togglePin(_ note: NoteItem) {
        var notes = savedNotes
        if let index = notes.firstIndex(where: { $0.id == note.id }) {
            notes[index].isPinned.toggle()
            savedNotes = notes
        }
    }

    private func scaleDownEditor() {
        closeEditor()
    }
    
    private func closeEditor() {
        autoSaveTask?.cancel()
        autoSaveTask = nil
        isEditingNewNote = false
        selectedNoteId = nil
        // Tiny delay to clear state after animation. A new session can start
        // inside the window (reopen a note, paste into a fresh one) — never
        // wipe that one's buffer.
        let closingId = editorNoteId
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard editorNoteId == closingId, !isEditingNewNote, selectedNoteId == nil else { return }
            editorTitle = ""
            editorContent = ""
            editorStyledText = nil
        }
        updateLayoutState()
    }

    private func updateLayoutState() {
        let newState: NotesLayoutState
        if enableNotes && (isEditingNewNote || selectedNoteId != nil) {
            newState = .editor
        } else if showSplitView {
            newState = .split
        } else {
            newState = .list
        }

        if coordinator.notesLayoutState != newState {
            coordinator.notesLayoutState = newState
        }
    }
}

// MARK: - Subviews

struct NotchClipboardList: View {
    @EnvironmentObject var vm: MetamorphiaViewModel
    @ObservedObject var clipboardManager = ClipboardManager.shared
    @State private var hoveredItemId: UUID?
    @State private var justCopiedId: UUID?
    @State private var suppressionToken = UUID()
    @State private var isSuppressing = false
    @State private var showClearHistoryAlert = false
    @State private var autoCloseToken = UUID()
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Clipboard")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                
                Spacer()
                
                if !clipboardManager.clipboardHistory.isEmpty {
                    Button(action: { showClearHistoryAlert = true }) {
                        Image(systemName: "trash")
                            .font(.system(size: 14))
                            .foregroundStyle(.red)
                            .padding(6)
                            .background(Color.white.opacity(0.1))
                            .clipShape(Circle())
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 12)
            
            if clipboardManager.clipboardHistory.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary.opacity(0.3))
                    Text("No copies yet")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("Copy text to see it here")
                        .font(.caption)
                        .foregroundStyle(.secondary.opacity(0.7))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 30) // Add padding so it's not touching header
            } else {
                ZStack {
                    ScrollView {
                        LazyVStack(spacing: 4) { // Tighter spacing
                            ForEach(clipboardManager.clipboardHistory) { item in
                                NotchClipboardItemRow(
                                    item: item,
                                    isHovered: hoveredItemId == item.id,
                                    justCopied: justCopiedId == item.id
                                )
                                .contentShape(Rectangle())
                                .onHover { isHovered in
                                    hoveredItemId = isHovered ? item.id : nil
                                }
                                .onTapGesture {
                                    clipboardManager.copyToClipboard(item)
                                    withAnimation {
                                        justCopiedId = item.id
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                        if justCopiedId == item.id {
                                            withAnimation {
                                                justCopiedId = nil
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                    }

                    LinearGradient(colors: [Color.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 16)
                        .allowsHitTesting(false)
                        .frame(maxHeight: .infinity, alignment: .top)

                    LinearGradient(colors: [.clear, Color.black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 16)
                        .allowsHitTesting(false)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .onHover { hovering in
            updateSuppression(for: hovering)
        }
        .onDisappear {
            updateSuppression(for: false)
        }
        .alert("Clear Clipboard History?", isPresented: $showClearHistoryAlert) {
            Button("Clear History", role: .destructive) {
                clipboardManager.clearHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes every saved clipboard item from the notch tab.")
        }
        .onChange(of: showClearHistoryAlert) { _, isShowing in
            vm.setAutoCloseSuppression(isShowing, token: autoCloseToken)
        }
        .onAppear {
            if !clipboardManager.isMonitoring {
                clipboardManager.startMonitoring()
            }
        }
    }

    private func updateSuppression(for hovering: Bool) {
        guard hovering != isSuppressing else { return }
        isSuppressing = hovering
        vm.setScrollGestureSuppression(hovering, token: suppressionToken)
    }
}

struct NotchClipboardItemRow: View {
    let item: ClipboardItem
    let isHovered: Bool
    let justCopied: Bool
    @State private var thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 12) {
            if item.type == .image, let nsImage = thumbnail {
                 Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.1), lineWidth: 0.5))
            } else {
                Image(systemName: justCopied ? "checkmark.circle.fill" : item.type.icon)
                    .font(.system(size: 14))
                    .foregroundColor(justCopied ? .green : .blue)
                    .frame(width: 20)
            }
            
            VStack(alignment: .leading, spacing: 4) {
                Text(item.preview)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                
                HStack {
                    Text(item.type.displayName)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(timeAgoString(from: item.timestamp))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(isHovered ? 0.3 : 0.15))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: item.imageFileName) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        guard item.type == .image, let fileName = item.imageFileName else {
            thumbnail = nil
            return
        }
        // Serve an already-decoded thumbnail synchronously when available so the row never flashes empty.
        if let cached = NoteImageThumbnails.cachedThumbnail(fileName: fileName, maxPixelSize: Self.maxPixelSize) {
            thumbnail = cached
            return
        }
        let fileURL = ClipboardManager.clipboardDataDirectory.appendingPathComponent(fileName)
        thumbnail = await NoteImageThumbnails.thumbnail(fileURL: fileURL, fileName: fileName, pointSize: 32)
    }

    private static let maxPixelSize = Int((32 * (NSScreen.main?.backingScaleFactor ?? 2.0)).rounded())

    private func timeAgoString(from date: Date) -> String {
        let interval = Date().timeIntervalSince(date)
        if interval < 60 { return String(localized: "Just now") }
        if interval < 3600 { return String(localized: "\(Int(interval/60))m") }
        return String(localized: "\(Int(interval/3600))h")
    }
}


struct NoteListView: View {
    @EnvironmentObject var vm: MetamorphiaViewModel
    let notes: [NoteItem]
    let onSelect: (NoteItem) -> Void
    let onCreate: () -> Void
    let onDelete: (IndexSet) -> Void
    let onDeleteItem: (NoteItem) -> Void
    let onClearAll: () -> Void
    let onTogglePin: (NoteItem) -> Void
    let onCreateFromClipboard: () -> Void
    let onExport: (NoteItem, NoteExporter.Format) -> Void

    /// Hand-stuck tilts for the wall, cycled by position; a hover straightens
    /// the card out.
    private static let tilts: [Double] = [-1.1, 0.8, -0.5, 1.2, 0.4, -0.9]

    @Default(.enableNoteSearch) var enableNoteSearch
    @Default(.enableNoteColorFiltering) var enableNoteColorFiltering
    @Default(.enableCreateFromClipboard) var enableCreateFromClipboard
    
    @State private var searchText = ""
    @State private var selectedColorFilter: Int? = nil
    @State private var isSearchExpanded = false
    @State private var suppressionToken = UUID()
    @State private var isSuppressing = false
    @State private var showClearNotesAlert = false
    @State private var autoCloseToken = UUID()

    var sortedNotes: [NoteItem] {
        var filtered = searchText.isEmpty ? notes : notes.filter { 
            $0.title.localizedCaseInsensitiveContains(searchText) || 
            $0.content.localizedCaseInsensitiveContains(searchText)
        }
        
        if let colorIndex = selectedColorFilter {
            filtered = filtered.filter { $0.colorIndex == colorIndex }
        }
        
        return filtered.sorted { 
            if $0.isPinned != $1.isPinned {
                return $0.isPinned
            }
            return $0.creationDate > $1.creationDate
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Notes")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                
                Spacer()
                
                if enableNoteSearch || enableNoteColorFiltering {
                    Button(action: { 
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            isSearchExpanded.toggle()
                        }
                    }) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14, weight: isSearchExpanded ? .bold : .medium))
                            .symbolVariant(isSearchExpanded ? .circle.fill : .none)
                            .frame(width: 16, height: 16) // Fixed frame to stabilize
                            .foregroundStyle(isSearchExpanded ? .blue : .white.opacity(0.6))
                            .padding(5)
                            .background(Color.white.opacity(0.1))
                            .clipShape(Circle())
                    }
                    .buttonStyle(PlainButtonStyle())
                }

                if enableCreateFromClipboard {
                    Button(action: onCreateFromClipboard) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 13))
                            .frame(width: 16, height: 16)
                            .foregroundStyle(.white.opacity(0.6))
                            .padding(5)
                            .background(Color.white.opacity(0.1))
                            .clipShape(Circle())
                    }
                    .buttonStyle(PlainButtonStyle())
                    .help("Create from Clipboard")
                }
                
                if !notes.isEmpty {
                    Button(action: { showClearNotesAlert = true }) {
                        Image(systemName: "trash")
                            .font(.system(size: 14))
                            .frame(width: 16, height: 16)
                            .foregroundStyle(.red)
                            .padding(5)
                            .background(Color.white.opacity(0.1))
                            .clipShape(Circle())
                    }
                    .buttonStyle(PlainButtonStyle())
                }

                Button(action: onCreate) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 16, height: 16)
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Color.white.opacity(0.1))
                        .clipShape(Circle())
                }
                .buttonStyle(PlainButtonStyle())
            }
            .padding(.horizontal, 16) // Reduced from 20
            .padding(.top, 8)
            .padding(.bottom, isSearchExpanded ? 4 : 2)

            if isSearchExpanded {
                VStack(spacing: 6) {
                    if enableNoteSearch && !notes.isEmpty {
                        HStack {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            TextField("Search notes...", text: $searchText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                            if !searchText.isEmpty {
                                Button(action: { searchText = "" }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4) // Reduced from 6
                        .background(Color.white.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 16)
                    }
                    
                    if enableNoteColorFiltering && !notes.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) { // Reduced from 8
                                Button(action: { selectedColorFilter = nil }) {
                                    Text("All")
                                        .font(.system(size: 10, weight: .medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(selectedColorFilter == nil ? Color.blue.opacity(0.3) : Color.white.opacity(0.1))
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                
                                ForEach(0..<NoteItem.paperColors.count, id: \.self) { index in
                                    Circle()
                                        .fill(NoteItem.paperColors[index])
                                        .frame(width: 14, height: 14)
                                        .overlay(
                                            Circle()
                                                .stroke(Color.white, lineWidth: selectedColorFilter == index ? 2 : 0)
                                                .padding(-2)
                                        )
                                        .onTapGesture {
                                            withAnimation {
                                                selectedColorFilter = (selectedColorFilter == index) ? nil : index
                                            }
                                        }
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .padding(.bottom, 10)
            }
            if sortedNotes.isEmpty {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Image(systemName: searchText.isEmpty ? "note.text" : "magnifyingglass")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary.opacity(0.4))
                        Text(searchText.isEmpty ? "No notes yet" : "No results found")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary.opacity(0.8))
                    }
                    .padding(.top, 10)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ZStack {
                    ScrollView {
                        // The sticky wall: every note is a miniature paper square.
                        let columns = [GridItem(.adaptive(minimum: 165, maximum: 250), spacing: 10)]

                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(Array(sortedNotes.enumerated()), id: \.element.id) { index, note in
                                StickyNoteCard(
                                    note: note,
                                    tilt: Self.tilts[index % Self.tilts.count],
                                    onDelete: { onDeleteItem(note) },
                                    onTogglePin: { onTogglePin(note) },
                                    onExport: { format in onExport(note, format) }
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    onSelect(note)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .padding(.bottom, 20)
                    }

                    LinearGradient(colors: [Color.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 16)
                        .allowsHitTesting(false)
                        .frame(maxHeight: .infinity, alignment: .top)

                    LinearGradient(colors: [.clear, Color.black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 16)
                        .allowsHitTesting(false)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .onHover { hovering in
            updateSuppression(for: hovering)
        }
        .onDisappear {
            updateSuppression(for: false)
        }
        .alert("Delete All Notes?", isPresented: $showClearNotesAlert) {
            Button("Delete", role: .destructive) {
                onClearAll()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes every saved note and its attachments.")
        }
        .onChange(of: showClearNotesAlert) { _, isShowing in
            vm.setAutoCloseSuppression(isShowing, token: autoCloseToken)
        }
    }

    private func updateSuppression(for hovering: Bool) {
        guard hovering != isSuppressing else { return }
        isSuppressing = hovering
        vm.setScrollGestureSuppression(hovering, token: suppressionToken)
    }
}

/// A note on the wall, drawn as a miniature sticky: paper body, darker
/// same-hue strip along the top, ink text. Sits slightly hand-tilted until a
/// hover straightens and lifts it. Everything beyond open/delete lives in the
/// context menu.
struct StickyNoteCard: View {
    let note: NoteItem
    let tilt: Double
    let onDelete: () -> Void
    let onTogglePin: () -> Void
    let onExport: (NoteExporter.Format) -> Void
    @State private var isHovered = false
    @State private var thumbnail: NSImage?
    @Default(.enableNotePinning) var enableNotePinning

    var body: some View {
        VStack(spacing: 0) {
            // The strip: delete on hover (where Stickies keeps its close box),
            // pin state, age.
            HStack(spacing: 5) {
                if isHovered {
                    Button(action: onDelete) {
                        Image(systemName: "xmark")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(StickyInk.inkColor.opacity(0.6))
                            .frame(width: 12, height: 12)
                            .background(Circle().fill(StickyInk.inkColor.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                }
                if note.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 7))
                        .foregroundStyle(StickyInk.inkColor.opacity(0.55))
                }
                Spacer(minLength: 0)
                Text(timeAgoString(from: note.creationDate))
                    .font(.system(size: 9))
                    .foregroundStyle(StickyInk.inkColor.opacity(0.45))
            }
            .padding(.horizontal, 7)
            .frame(height: 17)
            .frame(maxWidth: .infinity)
            .background(note.stripColor)

            VStack(alignment: .leading, spacing: 3) {
                Text(note.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StickyInk.inkColor)
                    .lineLimit(1)

                Text(note.content.isEmpty ? "No content" : note.content)
                    .font(.system(size: 10))
                    .foregroundStyle(StickyInk.inkColor.opacity(note.content.isEmpty ? 0.4 : 0.75))
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 0)

                if let nsImage = thumbnail {
                    HStack {
                        Spacer(minLength: 0)
                        Image(nsImage: nsImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 30, height: 30)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(StickyInk.inkColor.opacity(0.15), lineWidth: 1))
                    }
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(height: 112)
        .background(note.paperColor)
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .rotationEffect(.degrees(isHovered ? 0 : tilt))
        .scaleEffect(isHovered ? 1.03 : 1)
        .shadow(color: .black.opacity(isHovered ? 0.5 : 0.32), radius: isHovered ? 7 : 4, x: 0, y: 3)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            if enableNotePinning {
                Button(note.isPinned ? "Unpin" : "Pin", action: onTogglePin)
            }
            Button("Copy", action: copyNote)
            Menu("Export") {
                ForEach(NoteExporter.Format.allCases) { format in
                    Button(format.rawValue) { onExport(format) }
                }
            }
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
        .task(id: note.imageFileName) {
            await loadThumbnail()
        }
    }

    private func copyNote() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(note.content, forType: .string)

        // Also copy image data if present. Read + decode off the main thread so a
        // large note image doesn't allocate a full uncompressed TIFF buffer on the UI.
        let noteForCopy = note
        Task.detached(priority: .userInitiated) {
            guard let imageData = noteForCopy.getImageData(),
                  let tiffData = NSImage(data: imageData)?.tiffRepresentation else { return }
            await MainActor.run {
                pasteboard.setData(tiffData, forType: .tiff)
            }
        }

        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
    }

    private func loadThumbnail() async {
        guard let fileName = note.imageFileName else {
            thumbnail = nil
            return
        }
        if let cached = NoteImageThumbnails.cachedThumbnail(fileName: fileName, maxPixelSize: Self.maxPixelSize) {
            thumbnail = cached
            return
        }
        let fileURL = NoteItem.noteImageDataDirectory.appendingPathComponent(fileName)
        thumbnail = await NoteImageThumbnails.thumbnail(fileURL: fileURL, fileName: fileName, pointSize: 30)
    }

    private static let maxPixelSize = Int((30 * (NSScreen.main?.backingScaleFactor ?? 2.0)).rounded())

    private func timeAgoString(from date: Date) -> String {
        let interval = Date().timeIntervalSince(date)
        if interval < 60 { return String(localized: "Just now") }
        if interval < 3600 { return String(localized: "\(Int(interval/60))m") }
        if interval < 86400 { return String(localized: "\(Int(interval/3600))h") }
        return date.formatted(.dateTime.day().month())
    }
}

/// The open note, drawn as a full sticky: a darker same-hue strip along the
/// top carries the chrome (back, pen tools, export, paper color, done), and
/// everything below it is paper — bold ink title, then the leveled-list body.
struct NoteEditorView: View {
    @Binding var title: String
    @Binding var content: String
    @Binding var imageData: Data?
    @Binding var colorIndex: Int
    let styledText: NSAttributedString?
    @ObservedObject var controller: StickyNoteController
    let onSave: () -> Void
    let cancelAction: () -> Void
    let onExport: (NoteExporter.Format) -> Void
    let isNew: Bool

    init(
        title: Binding<String>,
        content: Binding<String>,
        imageData: Binding<Data?>,
        colorIndex: Binding<Int>,
        styledText: NSAttributedString?,
        controller: StickyNoteController,
        onSave: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onExport: @escaping (NoteExporter.Format) -> Void,
        isNew: Bool
    ) {
        self._title = title
        self._content = content
        self._imageData = imageData
        self._colorIndex = colorIndex
        self.styledText = styledText
        self.controller = controller
        self.onSave = onSave
        self.cancelAction = onCancel
        self.onExport = onExport
        self.isNew = isNew
    }

    @State private var previewImage: NSImage?

    private static let paperNames = ["Yellow", "Blue", "Pink", "Green", "Purple", "Orange"]

    private var paper: Color { paletteColor(NoteItem.paperColors) }
    private var strip: Color { paletteColor(NoteItem.stripColors) }

    private func paletteColor(_ palette: [Color]) -> Color {
        (0..<palette.count).contains(colorIndex) ? palette[colorIndex] : palette[0]
    }

    var body: some View {
        VStack(spacing: 0) {
            stripBar
            paperBody
        }
        .background(paper)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: 10, x: 0, y: 5)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 12)
        // The paper is light inside a dark panel; native controls on it
        // (text fields, menus) should render for light surroundings.
        .environment(\.colorScheme, .light)
        .onChange(of: imageData, initial: true) { _, newData in
            // Decode the attached image once when it changes instead of on every
            // body recompute (the text binding makes body run on each keystroke).
            previewImage = newData.flatMap { NSImage(data: $0) }
        }
    }

    // MARK: Strip

    private var stripBar: some View {
        HStack(spacing: 12) {
            Button(action: cancelAction) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Notes")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(StickyInk.inkColor.opacity(0.6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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
                    Button(format.rawValue) { onExport(format) }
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
            .help("Paper color")

            Button(action: onSave) {
                Text("Done")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(StickyInk.inkColor)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .frame(maxWidth: .infinity)
        .background(strip)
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
        VStack(alignment: .leading, spacing: 0) {
            TextField("Title", text: $title)
                .textFieldStyle(.plain)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(StickyInk.inkColor)
                .tint(StickyInk.inkColor)
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 2)

            ZStack(alignment: .topLeading) {
                if content.isEmpty { // Placeholder
                    Text("Start typing…")
                        .font(.system(size: 13))
                        .foregroundStyle(StickyInk.inkColor.opacity(0.35))
                        .padding(.top, 8)
                        .padding(.leading, 19)
                        .allowsHitTesting(false)
                }

                StickyNoteTextView(
                    text: $content,
                    initialStyledText: styledText,
                    controller: controller,
                    fontSize: 13,
                    autofocus: isNew
                )
                .padding(.horizontal, 9)
                .padding(.trailing, imageData != nil ? 70 : 0)
                .frame(maxHeight: .infinity)

                // Image Overlay in Bottom Right
                if let nsImage = previewImage {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            ZStack(alignment: .topTrailing) {
                                Image(nsImage: nsImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 55, height: 55)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(StickyInk.inkColor.opacity(0.2), lineWidth: 1))
                                    .shadow(color: .black.opacity(0.25), radius: 4, x: 0, y: 2)

                                Button(action: {
                                    withAnimation {
                                        imageData = nil
                                    }
                                }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 14))
                                        .foregroundStyle(.white.opacity(0.95), StickyInk.inkColor.opacity(0.6))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 4, y: -4) // Move out slightly for better accessibility
                            }
                            .padding(12)
                        }
                    }
                }

                if Defaults[.enableNoteCharCount] {
                    // Bottom-left; the attached image already owns bottom-right.
                    VStack {
                        Spacer()
                        HStack {
                            Text("\(content.count) chars")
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
