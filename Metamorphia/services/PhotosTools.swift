/*
 * Metamorphia
 * Photo library tools.
 *
 * Three layers, cheapest first:
 *   1. `photos_search`      — structured PhotoKit query (dates, albums,
 *                             screenshots/selfies/favorites, near a place).
 *   2. `photos_find_text`   — Vision OCR across candidate images, so
 *                             "the screenshot with the error message" is
 *                             findable by what the picture SAYS.
 *   3. `photos_open_in_app` — hand a semantic query ("photos of my dog") to
 *                             the Photos app's own search, which is the only
 *                             place Apple exposes that index.
 *
 * Everything runs locally; no image ever leaves the machine.
 */

import Foundation
import AppKit
import CoreLocation
import Photos
import Vision
import MetamorphiaAgentKit

// MARK: - Shared

private enum PhotoLibraryAccess {
    /// Request read access on first use; returns nil when granted, else the
    /// message the tool should surface.
    static func ensureAuthorized() async -> String? {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        switch status {
        case .authorized, .limited:
            return nil
        default:
            return "Photo library access is not granted. Allow it in System Settings → Privacy & Security → Photos, then try again."
        }
    }

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func parseDate(_ string: String) -> Date? {
        let formats = ["yyyy-MM-dd HH:mm", "yyyy-MM-dd"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: string) { return date }
        }
        return nil
    }

    /// Describe an asset in one line for the model.
    static func describe(_ asset: PHAsset) -> String {
        var parts: [String] = []
        parts.append(asset.mediaType == .video ? "video" : "photo")
        if let date = asset.creationDate { parts.append(dayFormatter.string(from: date)) }
        parts.append("\(asset.pixelWidth)×\(asset.pixelHeight)")
        if asset.isFavorite { parts.append("favorite") }
        if asset.mediaSubtypes.contains(.photoScreenshot) { parts.append("screenshot") }
        if let location = asset.location {
            parts.append(String(format: "%.4f,%.4f", location.coordinate.latitude, location.coordinate.longitude))
        }
        parts.append("id:\(asset.localIdentifier.prefix(36))")
        return "• " + parts.joined(separator: " · ")
    }

    /// Run a fetch on the given options, optionally restricted to an album.
    static func fetchAssets(
        albumName: String?,
        category: String?,
        options: PHFetchOptions
    ) -> PHFetchResult<PHAsset> {
        if let albumName, !albumName.isEmpty {
            let collections = PHAssetCollection.fetchAssetCollections(
                with: .album, subtype: .any, options: nil
            )
            var match: PHAssetCollection?
            collections.enumerateObjects { collection, _, stop in
                if collection.localizedTitle?.localizedCaseInsensitiveContains(albumName) == true {
                    match = collection
                    stop.pointee = true
                }
            }
            if let match {
                return PHAsset.fetchAssets(in: match, options: options)
            }
        }

        if let category, let subtype = smartAlbumSubtype(category) {
            let smart = PHAssetCollection.fetchAssetCollections(
                with: .smartAlbum, subtype: subtype, options: nil
            )
            if let collection = smart.firstObject {
                return PHAsset.fetchAssets(in: collection, options: options)
            }
        }

        return PHAsset.fetchAssets(with: options)
    }

    static func smartAlbumSubtype(_ category: String) -> PHAssetCollectionSubtype? {
        switch category.lowercased() {
        case "favorites":   return .smartAlbumFavorites
        case "screenshots": return .smartAlbumScreenshots
        case "selfies":     return .smartAlbumSelfPortraits
        case "panoramas":   return .smartAlbumPanoramas
        case "videos":      return .smartAlbumVideos
        case "live":        return .smartAlbumLivePhotos
        case "recent":      return .smartAlbumRecentlyAdded
        case "bursts":      return .smartAlbumBursts
        case "portraits":   return .smartAlbumDepthEffect
        default:            return nil
        }
    }

    /// Build fetch options from the shared date/limit arguments.
    static func options(from args: [String: Any], defaultLimit: Int) -> (PHFetchOptions, String?) {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        var predicates: [NSPredicate] = []
        if let since = args["since"] as? String, !since.isEmpty {
            guard let date = parseDate(since) else { return (options, "Could not read '\(since)' as a date. Use YYYY-MM-DD.") }
            predicates.append(NSPredicate(format: "creationDate >= %@", date as NSDate))
        }
        if let until = args["until"] as? String, !until.isEmpty {
            guard let date = parseDate(until) else { return (options, "Could not read '\(until)' as a date. Use YYYY-MM-DD.") }
            predicates.append(NSPredicate(format: "creationDate <= %@", date as NSDate))
        }
        if !predicates.isEmpty {
            options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        }
        options.fetchLimit = min(max((args["limit"] as? Int) ?? defaultLimit, 1), 200)
        return (options, nil)
    }
}

// MARK: - Structured search

public struct PhotosSearchTool: ToolDefinition {
    public let name = "photos_search"
    public let description = "Search the user's photo library by date range, album, or category (screenshots, favorites, selfies, videos, panoramas, portraits, live, recent, bursts), optionally near a place. Returns dates, dimensions, locations, and asset ids — use photos_export to get actual files. For content-based searches like 'photos of my dog', use photos_open_in_app instead."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "category": JSONSchema.enumString(
                description: "Smart-album category to search within.",
                values: ["favorites", "screenshots", "selfies", "panoramas", "videos", "live", "recent", "bursts", "portraits"]
            ),
            "album": JSONSchema.string(description: "Album name to search within (partial match)."),
            "since": JSONSchema.string(description: "Only photos on/after this date, YYYY-MM-DD."),
            "until": JSONSchema.string(description: "Only photos on/before this date, YYYY-MM-DD."),
            "near": JSONSchema.string(description: "Only photos taken within ~25km of this place, e.g. 'Taipei'."),
            "limit": JSONSchema.integer(description: "Maximum results (default 20, max 200)."),
        ])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = (try? parseArguments(arguments)) ?? [:]
        if let denial = await PhotoLibraryAccess.ensureAuthorized() { return denial }

        let (options, dateError) = PhotoLibraryAccess.options(from: args, defaultLimit: 20)
        if let dateError { return "Error: \(dateError)" }

        // Location filter needs the coordinate before we walk the results.
        var center: CLLocationCoordinate2D?
        if let near = args["near"] as? String, !near.isEmpty {
            guard let placemark = try? await CLGeocoder().geocodeAddressString(near).first,
                  let location = placemark.location else {
                return "Error: could not find a place called '\(near)'."
            }
            center = location.coordinate
            // Location filtering happens post-fetch, so widen the fetch.
            options.fetchLimit = 0
        }

        let result = PhotoLibraryAccess.fetchAssets(
            albumName: args["album"] as? String,
            category: args["category"] as? String,
            options: options
        )
        guard result.count > 0 else { return "No photos matched." }

        var assets: [PHAsset] = []
        let wanted = min(max((args["limit"] as? Int) ?? 20, 1), 200)
        result.enumerateObjects { asset, _, stop in
            if let center {
                guard let location = asset.location else { return }
                let distance = CLLocation(latitude: center.latitude, longitude: center.longitude)
                    .distance(from: location)
                guard distance <= 25_000 else { return }
            }
            assets.append(asset)
            if assets.count >= wanted { stop.pointee = true }
        }

        guard !assets.isEmpty else { return "No photos matched." }
        let header = "\(assets.count) match(es)" + (result.count > assets.count ? " (of \(result.count) scanned)" : "") + ":"
        return header + "\n" + assets.map(PhotoLibraryAccess.describe).joined(separator: "\n")
    }
}

// MARK: - Export

public struct PhotosExportTool: ToolDefinition {
    public let name = "photos_export"
    public let description = "Export photos out of the library to a folder on disk so they can be attached, edited, or opened. Takes asset ids from photos_search, or exports the most recent N."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "asset_ids": JSONSchema.array(
                items: JSONSchema.string(description: "Asset id"),
                description: "Asset ids from photos_search. Omit to export the most recent photos."
            ),
            "recent": JSONSchema.integer(description: "Export this many most-recent photos when no ids are given."),
            "destination": JSONSchema.string(description: "Folder to write into. Defaults to ~/Downloads/Metamorphia Photos."),
        ])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = (try? parseArguments(arguments)) ?? [:]
        if let denial = await PhotoLibraryAccess.ensureAuthorized() { return denial }

        var assets: [PHAsset] = []
        if let ids = args["asset_ids"] as? [String], !ids.isEmpty {
            let result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            result.enumerateObjects { asset, _, _ in assets.append(asset) }
        } else {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.fetchLimit = min(max((args["recent"] as? Int) ?? 5, 1), 50)
            let result = PHAsset.fetchAssets(with: options)
            result.enumerateObjects { asset, _, _ in assets.append(asset) }
        }
        guard !assets.isEmpty else { return "No photos to export." }

        let destination: URL
        if let raw = args["destination"] as? String, !raw.isEmpty {
            destination = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        } else {
            destination = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads/Metamorphia Photos", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        var written: [String] = []
        for asset in assets {
            guard let resource = PHAssetResource.assetResources(for: asset).first else { continue }
            let target = destination.appendingPathComponent(resource.originalFilename)
            try? FileManager.default.removeItem(at: target)
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let ok: Bool = await withCheckedContinuation { continuation in
                PHAssetResourceManager.default().writeData(
                    for: resource, toFile: target, options: options
                ) { error in continuation.resume(returning: error == nil) }
            }
            if ok { written.append(target.path) }
        }

        guard !written.isEmpty else { return "Error: could not export any of the requested photos." }
        return "Exported \(written.count) file(s) to \(destination.path):\n"
            + written.prefix(20).map { "• \($0)" }.joined(separator: "\n")
    }
}

// MARK: - Text-in-image search (Vision)

public struct PhotosFindTextTool: ToolDefinition {
    public let name = "photos_find_text"
    public let description = "Find photos or screenshots that CONTAIN given text, by running on-device OCR over recent images. Use for 'the screenshot with the error message', 'the photo of the receipt from Tuesday', a whiteboard, a sign, a boarding pass."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "text": JSONSchema.string(description: "Words to look for inside the images."),
            "category": JSONSchema.enumString(
                description: "Narrow the scan — 'screenshots' is much faster and usually what's wanted.",
                values: ["screenshots", "favorites", "recent", "selfies", "portraits"]
            ),
            "since": JSONSchema.string(description: "Only scan images on/after this date, YYYY-MM-DD."),
            "scan_limit": JSONSchema.integer(description: "How many recent images to OCR (default 60, max 300). Higher is slower."),
        ], required: ["text"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let needle = try requiredString("text", from: args)
        if let denial = await PhotoLibraryAccess.ensureAuthorized() { return denial }

        var lookup = args
        lookup["limit"] = min(max((args["scan_limit"] as? Int) ?? 60, 1), 300)
        let (options, dateError) = PhotoLibraryAccess.options(from: lookup, defaultLimit: 60)
        if let dateError { return "Error: \(dateError)" }

        let result = PhotoLibraryAccess.fetchAssets(
            albumName: nil,
            category: (args["category"] as? String) ?? "screenshots",
            options: options
        )
        guard result.count > 0 else { return "No images to scan." }

        var assets: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image { assets.append(asset) }
        }

        var hits: [String] = []
        for asset in assets {
            guard let image = await Self.loadImage(asset) else { continue }
            guard let text = await Self.recognizeText(in: image) else { continue }
            if text.localizedCaseInsensitiveContains(needle) {
                let snippet = Self.snippet(around: needle, in: text)
                hits.append(PhotoLibraryAccess.describe(asset) + "\n    “\(snippet)”")
                if hits.count >= 10 { break }
            }
        }

        guard !hits.isEmpty else {
            return "Scanned \(assets.count) image(s); none contained “\(needle)”. Try a larger scan_limit, a different category, or photos_open_in_app for a visual search."
        }
        return "Found “\(needle)” in \(hits.count) image(s) (scanned \(assets.count)):\n"
            + hits.joined(separator: "\n")
    }

    private static func loadImage(_ asset: PHAsset) async -> CGImage? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.isSynchronous = false
        let target = CGSize(width: 1600, height: 1600)
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset, targetSize: target, contentMode: .aspectFit, options: options
            ) { image, _ in
                continuation.resume(returning: image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            }
        }
    }

    private static func recognizeText(in image: CGImage) async -> String? {
        await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, _ in
                let observations = request.results as? [VNRecognizedTextObservation] ?? []
                let text = observations
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: " ")
                continuation.resume(returning: text.isEmpty ? nil : text)
            }
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }

    private static func snippet(around needle: String, in text: String) -> String {
        guard let range = text.range(of: needle, options: .caseInsensitive) else {
            return String(text.prefix(90))
        }
        let start = text.index(range.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Hand off to the Photos app's own search

public struct PhotosOpenInAppTool: ToolDefinition {
    public let name = "photos_open_in_app"
    public let description = "Open the Photos app and run ITS search for a natural-language query — 'dogs', 'beach', 'Anna', 'receipts'. Apple's semantic photo index (faces, scenes, objects) is only reachable this way; PhotoKit can't query it. Use when the user wants photos of a SUBJECT rather than by date/album."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "query": JSONSchema.string(description: "What to search Photos for, e.g. 'dog', 'sunset', 'Anna'."),
        ], required: ["query"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let query = try requiredString("query", from: args)

        // Photos exposes no search URL, so this drives its own search field:
        // activate, focus search (⌥⌘F), type, return.
        let script = """
        tell application "Photos" to activate
        delay 1.2
        tell application "System Events"
            tell process "Photos"
                keystroke "f" using {option down, command down}
                delay 0.6
                keystroke "\(AppleScriptEscaping.escape(query))"
                delay 0.9
                key code 36
            end tell
        end tell
        """
        do {
            _ = try await AppleScriptHelper.executeVoid(script)
        } catch {
            return "Error: could not drive the Photos app — \(error.localizedDescription). Metamorphia needs Accessibility permission in System Settings → Privacy & Security → Accessibility."
        }
        return "Searched Photos for “\(query)” — the results are on screen. Use screen_perceive or capture_screen to read them, or ask the user to pick one."
    }
}

// MARK: - Registration

public enum PhotosTools {
    public static let allTools: [(tool: any ToolDefinition, category: ToolCategory)] = [
        (PhotosSearchTool(), .media),
        (PhotosFindTextTool(), .media),
        (PhotosExportTool(), .media),
        (PhotosOpenInAppTool(), .media),
    ]

    public static func register(into registry: ToolRegistry) {
        registry.register(allTools)
    }
}
