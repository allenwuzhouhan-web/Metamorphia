import Foundation
import MetamorphiaAgentKit

/// Apple Music library playback.
///
/// Before these tools existed the `.music` tool category was empty, so every
/// "play …" request fell through to `run_applescript` and the model had to
/// hand-write Music.app AppleScript — which it got wrong for anything past
/// play/pause. These cover the shapes people actually ask for: a song, a whole
/// album in track order, everything by an artist, a named playlist, a genre,
/// and their favorites.
///
/// Anything that plays more than one track is staged through a single reusable
/// user playlist (``MusicLibrary/queuePlaylistName``). Music.app has no
/// "play this set of tracks" verb — `play` takes one item — so a real playlist
/// is the only way to queue an album or an artist and have playback continue
/// past the first track.

// MARK: - Selection

/// What a `music_play` query names.
public enum MusicSelection: String, Sendable {
    case auto, song, album, artist, playlist, genre, favorites, library

    var needsQuery: Bool {
        switch self {
        case .favorites, .library: return false
        default: return true
        }
    }
}

// MARK: - Library scripting

enum MusicLibrary {
    /// Staging playlist for multi-track selections. Reused and refilled rather
    /// than recreated, so the user's sidebar gains one entry, not one per play.
    static let queuePlaylistName = "Metamorphia Queue"
    static let maxQueuedTracks = 500

    /// Music 1.5 (macOS 15.4) renamed the track property `loved` to `favorited`.
    /// AppleScript resolves terminology at compile time, so a script naming the
    /// wrong one fails outright — run the modern spelling first and fall back.
    static func runFavoriteAware(_ makeScript: (String) -> String) async throws -> String {
        do {
            return try await AppleScriptRunner.runThrowing(makeScript("favorited"))
        } catch {
            return try await AppleScriptRunner.runThrowing(makeScript("loved"))
        }
    }

    /// Resolves the main library, whose name is localized and whose accessor
    /// has changed across Music versions.
    private static let resolveLibrary = """
        set libRef to missing value
        try
            set libRef to library playlist 1
        end try
        if libRef is missing value then
            try
                set libRef to (first playlist whose special kind is Library)
            end try
        end if
        if libRef is missing value then set libRef to playlist 1
    """

    /// Insertion sort over two plain lists — no Apple Events inside the loop,
    /// so it stays cheap even though it is quadratic.
    private static let sortHandler = """
    on sortByKey(itemList, keyList)
        set sortedItems to {}
        set sortedKeys to {}
        repeat with i from 1 to (count of itemList)
            set thisItem to item i of itemList
            set thisKey to item i of keyList
            set placed to false
            repeat with j from 1 to (count of sortedKeys)
                if thisKey < (item j of sortedKeys) then
                    set sortedItems to (items 1 thru (j - 1) of sortedItems) & {thisItem} & (items j thru -1 of sortedItems)
                    set sortedKeys to (items 1 thru (j - 1) of sortedKeys) & {thisKey} & (items j thru -1 of sortedKeys)
                    set placed to true
                    exit repeat
                end if
            end repeat
            if not placed then
                set end of sortedItems to thisItem
                set end of sortedKeys to thisKey
            end if
        end repeat
        return sortedItems
    end sortByKey
    """

    // MARK: Match blocks

    /// Exact name first, then a substring match. Each block is a no-op once an
    /// earlier one has claimed the query, which is what makes `auto` a cascade.
    private static func songBlock(_ q: String) -> String {
        """
            if matchedKind is "" then
                try
                    set matchedTracks to (every track of libRef whose name is "\(q)")
                end try
                if (count of matchedTracks) is 0 then
                    try
                        set matchedTracks to (every track of libRef whose name contains "\(q)")
                    end try
                end if
                if (count of matchedTracks) > 0 then
                    set matchedTracks to {item 1 of matchedTracks}
                    set matchedKind to "song"
                    try
                        set matchedName to (name of item 1 of matchedTracks)
                        set matchedArtist to (artist of item 1 of matchedTracks)
                    end try
                end if
            end if
        """
    }

    private static func albumBlock(_ q: String) -> String {
        """
            if matchedKind is "" then
                set albumName to ""
                try
                    set albumName to album of (first track of libRef whose album is "\(q)")
                end try
                if albumName is "" then
                    try
                        set albumName to album of (first track of libRef whose album contains "\(q)")
                    end try
                end if
                if albumName is not "" then
                    set matchedTracks to (every track of libRef whose album is albumName)
                    set trackNumbers to {}
                    try
                        set trackNumbers to (get track number of every track of libRef whose album is albumName)
                    end try
                    if (count of trackNumbers) is (count of matchedTracks) then
                        set matchedTracks to my sortByKey(matchedTracks, trackNumbers)
                    end if
                    set matchedKind to "album"
                    set matchedName to albumName
                    try
                        set matchedArtist to (album artist of item 1 of matchedTracks)
                    end try
                    if matchedArtist is "" then
                        try
                            set matchedArtist to (artist of item 1 of matchedTracks)
                        end try
                    end if
                end if
            end if
        """
    }

    private static func artistBlock(_ q: String) -> String {
        """
            if matchedKind is "" then
                try
                    set matchedTracks to (every track of libRef whose artist is "\(q)")
                end try
                if (count of matchedTracks) is 0 then
                    try
                        set matchedTracks to (every track of libRef whose artist contains "\(q)")
                    end try
                end if
                if (count of matchedTracks) > 0 then
                    set matchedKind to "artist"
                    try
                        set matchedName to (artist of item 1 of matchedTracks)
                    end try
                end if
            end if
        """
    }

    private static func genreBlock(_ q: String) -> String {
        """
            if matchedKind is "" then
                try
                    set matchedTracks to (every track of libRef whose genre is "\(q)")
                end try
                if (count of matchedTracks) > 0 then
                    set matchedKind to "genre"
                    try
                        set matchedName to (genre of item 1 of matchedTracks)
                    end try
                end if
            end if
        """
    }

    private static func favoritesBlock(_ favoriteProperty: String) -> String {
        """
            if matchedKind is "" then
                try
                    set matchedTracks to (every track of libRef whose \(favoriteProperty) is true)
                end try
                if (count of matchedTracks) > 0 then set matchedKind to "favorites"
            end if
        """
    }

    /// `exactOnly` keeps `auto` from hijacking "play jazz" with a playlist
    /// merely named "Jazz Essentials"; an explicit kind:playlist still matches
    /// loosely, because there the user has said what they mean.
    private static func playlistBlock(_ q: String, exactOnly: Bool) -> String {
        let loose = exactOnly ? "" : """

                if playlistRef is missing value then
                    try
                        set playlistRef to (first playlist whose name contains "\(q)")
                    end try
                end if
        """
        return """
            set playlistRef to missing value
            try
                set playlistRef to (first playlist whose name is "\(q)")
            end try\(loose)
            if playlistRef is not missing value then
                set playlistName to ""
                set playlistCount to 0
                try
                    set playlistName to (name of playlistRef)
                    set playlistCount to (count of tracks of playlistRef)
                end try
                try
                    set shuffle enabled to shuffleWanted
                end try
                play playlistRef
                try
                    set shuffle enabled to shuffleWanted
                end try
                return "playlist" & tab & playlistName & tab & "" & tab & (playlistCount as text)
            end if
        """
    }

    // MARK: Script assembly

    static func playScript(
        query: String,
        kind: MusicSelection,
        shuffle: Bool,
        favoriteProperty: String
    ) -> String {
        let q = AppleScriptRunner.escape(query)
        var blocks: [String] = []

        if !query.isEmpty, kind == .playlist || kind == .auto {
            blocks.append(playlistBlock(q, exactOnly: kind == .auto))
        }
        switch kind {
        case .song: blocks.append(songBlock(q))
        case .album: blocks.append(albumBlock(q))
        case .artist: blocks.append(artistBlock(q))
        case .genre: blocks.append(genreBlock(q))
        case .favorites: blocks.append(favoritesBlock(favoriteProperty))
        case .playlist, .library: break
        case .auto:
            blocks.append(songBlock(q))
            blocks.append(albumBlock(q))
            blocks.append(artistBlock(q))
            blocks.append(genreBlock(q))
        }

        let wholeLibrary = kind == .library ? """
                try
                    set shuffle enabled to shuffleWanted
                end try
                play libRef
                try
                    set shuffle enabled to shuffleWanted
                end try
                return "library" & tab & "" & tab & "" & tab & ((count of tracks of libRef) as text)
        """ : ""

        return """
        \(sortHandler)

        tell application "Music"
            set shuffleWanted to \(shuffle)
        \(resolveLibrary)
            set matchedTracks to {}
            set matchedKind to ""
            set matchedName to ""
            set matchedArtist to ""
        \(wholeLibrary)
        \(blocks.joined(separator: "\n"))
            if matchedKind is "" then return "none"

            set matchedCount to (count of matchedTracks)
            if matchedCount > \(maxQueuedTracks) then
                set matchedTracks to items 1 thru \(maxQueuedTracks) of matchedTracks
            end if

            try
                set shuffle enabled to shuffleWanted
            end try

            if (count of matchedTracks) is 1 then
                play (item 1 of matchedTracks)
            else
                set queueRef to missing value
                try
                    set queueRef to (first user playlist whose name is "\(queuePlaylistName)")
                end try
                if queueRef is missing value then
                    try
                        set queueRef to (make new user playlist with properties {name:"\(queuePlaylistName)"})
                    end try
                end if
                if queueRef is missing value then
                    play (item 1 of matchedTracks)
                else
                    try
                        delete (every track of queueRef)
                    end try
                    repeat with trackRef in matchedTracks
                        try
                            duplicate (contents of trackRef) to queueRef
                        end try
                    end repeat
                    play queueRef
                end if
            end if

            try
                set shuffle enabled to shuffleWanted
            end try
            return matchedKind & tab & matchedName & tab & matchedArtist & tab & (matchedCount as text)
        end tell
        """
    }

    static func controlScript(body: String) -> String {
        """
        tell application "Music"
            \(body)
        end tell
        """
    }

    static func nowPlayingScript(favoriteProperty: String) -> String {
        """
        tell application "Music"
            if not (exists current track) then return "idle"
            set trackName to ""
            set trackArtist to ""
            set trackAlbum to ""
            set favoriteFlag to "no"
            set elapsed to 0
            set total to 0
            set sourceName to ""
            try
                set trackName to (name of current track)
                set trackArtist to (artist of current track)
                set trackAlbum to (album of current track)
                set total to (duration of current track)
            end try
            try
                if (\(favoriteProperty) of current track) then set favoriteFlag to "yes"
            end try
            try
                set elapsed to player position
            end try
            try
                set sourceName to (name of current playlist)
            end try
            return (player state as text) & tab & trackName & tab & trackArtist & tab & trackAlbum & tab & favoriteFlag & tab & (elapsed as text) & tab & (total as text) & tab & sourceName
        end tell
        """
    }

    static func playlistsScript(filter: String) -> String {
        // Skip our own staging playlist — it is an implementation detail, and
        // offering it back as something to play would be a loop.
        var conditions = ["playlistName is not \"\(queuePlaylistName)\""]
        if !filter.isEmpty {
            conditions.append("playlistName contains \"\(AppleScriptRunner.escape(filter))\"")
        }
        return """
        tell application "Music"
            set listing to ""
            repeat with playlistRef in (every user playlist)
                set playlistName to ""
                try
                    set playlistName to (name of playlistRef)
                end try
                if playlistName is not "" and \(conditions.joined(separator: " and ")) then
                    set trackTotal to 0
                    try
                        set trackTotal to (count of tracks of playlistRef)
                    end try
                    if listing is not "" then set listing to listing & linefeed
                    set listing to listing & playlistName & tab & (trackTotal as text)
                end if
            end repeat
            return listing
        end tell
        """
    }

    static func favoriteScript(assignment: String) -> String {
        """
        tell application "Music"
            if not (exists current track) then return "idle"
            \(assignment)
            return (name of current track) & tab & (artist of current track)
        end tell
        """
    }

    /// Turns the tab-separated script result into the sentence the user hears.
    static func describe(_ raw: String, query: String, shuffle: Bool) -> String {
        let fields = raw.components(separatedBy: "\t")
        guard let kind = fields.first, kind != "none" else {
            return "Nothing in the Music library matched \"\(query)\"."
        }
        let name = fields.count > 1 ? fields[1] : ""
        let artist = fields.count > 2 ? fields[2] : ""
        let count = fields.count > 3 ? (Int(fields[3]) ?? 0) : 0
        let shuffled = shuffle ? " on shuffle" : ""

        switch kind {
        case "song":
            let by = artist.isEmpty ? "" : " by \(artist)"
            return "Playing \(name)\(by)."
        case "album":
            let by = artist.isEmpty ? "" : " by \(artist)"
            return "Playing the album \(name)\(by) — \(count) track(s)\(shuffled)."
        case "artist":
            return "Playing \(count) track(s) by \(name)\(shuffled)."
        case "genre":
            return "Playing \(count) \(name) track(s)\(shuffled)."
        case "playlist":
            return "Playing the playlist \(name) — \(count) track(s)\(shuffled)."
        case "favorites":
            return "Playing \(count) favorite track(s)\(shuffled)."
        case "library":
            return "Playing the whole library — \(count) track(s)\(shuffled)."
        default:
            return "Playing \(count) track(s)\(shuffled)."
        }
    }
}

// MARK: - music_play

public struct MusicPlayTool: ToolDefinition {
    public let name = "music_play"
    public let description = """
    Play from the user's Apple Music library: a song, a whole album in track \
    order, everything by an artist, a named playlist, a genre, their favorite \
    (hearted) tracks, or the entire library. Optionally shuffle. Prefer this \
    over run_applescript for any "play …" request. Use music_playlists first \
    when you need the exact name of a playlist.
    """

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "query": JSONSchema.string(
                description: "What to play — a song title, album name, artist, playlist name, or genre. Omit for kind \"favorites\" or \"library\"."
            ),
            "kind": JSONSchema.enumString(
                description: "What `query` names. \"auto\" (the default) tries an exact playlist name, then song, album, artist, genre.",
                values: ["auto", "song", "album", "artist", "playlist", "genre", "favorites", "library"]
            ),
            "shuffle": JSONSchema.boolean(description: "Shuffle the selection (default false)."),
        ], required: [])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let query = (optionalString("query", from: args) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = MusicSelection(rawValue: (optionalString("kind", from: args) ?? "auto").lowercased()) ?? .auto
        let shuffle = optionalBool("shuffle", from: args) ?? false

        if kind.needsQuery && query.isEmpty {
            return "Error: `query` is required when kind is \(kind.rawValue)."
        }

        let raw = try await MusicLibrary.runFavoriteAware { favoriteProperty in
            MusicLibrary.playScript(
                query: query,
                kind: kind,
                shuffle: shuffle,
                favoriteProperty: favoriteProperty
            )
        }
        return MusicLibrary.describe(raw, query: query, shuffle: shuffle)
    }
}

// MARK: - music_control

public struct MusicControlTool: ToolDefinition {
    public let name = "music_control"
    public let description = "Transport and playback settings for Music.app: play, pause, resume, next/previous track, stop, shuffle, repeat, volume, mute. For choosing what to play, use music_play instead."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "action": JSONSchema.enumString(
                description: "The playback action to take.",
                values: [
                    "play", "pause", "playpause", "next", "previous", "stop",
                    "shuffle_on", "shuffle_off", "repeat_off", "repeat_one",
                    "repeat_all", "mute", "unmute", "volume",
                ]
            ),
            "volume": JSONSchema.integer(
                description: "0–100. Required when action is \"volume\".",
                minimum: 0, maximum: 100
            ),
        ], required: ["action"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let action = try requiredString("action", from: args).lowercased()

        let body: String
        let reply: String
        switch action {
        case "play", "resume": body = "play"; reply = "Playing."
        case "pause": body = "pause"; reply = "Paused."
        case "playpause": body = "playpause"; reply = "Toggled playback."
        case "next": body = "next track"; reply = "Skipped to the next track."
        case "previous", "back": body = "previous track"; reply = "Went back a track."
        case "stop": body = "stop"; reply = "Stopped."
        case "shuffle_on": body = "set shuffle enabled to true"; reply = "Shuffle on."
        case "shuffle_off": body = "set shuffle enabled to false"; reply = "Shuffle off."
        case "repeat_off": body = "set song repeat to off"; reply = "Repeat off."
        case "repeat_one": body = "set song repeat to one"; reply = "Repeating this track."
        case "repeat_all": body = "set song repeat to all"; reply = "Repeating everything."
        case "mute": body = "set mute to true"; reply = "Muted."
        case "unmute": body = "set mute to false"; reply = "Unmuted."
        case "volume":
            guard let volume = optionalInt("volume", from: args) else {
                return "Error: `volume` (0–100) is required when action is \"volume\"."
            }
            let clamped = min(max(volume, 0), 100)
            body = "set sound volume to \(clamped)"
            reply = "Music volume set to \(clamped)%."
        default:
            return "Error: unknown action \"\(action)\"."
        }

        _ = try await AppleScriptRunner.runThrowing(MusicLibrary.controlScript(body: body))
        return reply
    }
}

// MARK: - music_now_playing

public struct MusicNowPlayingTool: ToolDefinition {
    public let name = "music_now_playing"
    public let description = "What Music.app is playing right now — title, artist, album, whether it is favorited, elapsed time, and the playlist it came from."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [:], required: [])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let raw = try await MusicLibrary.runFavoriteAware {
            MusicLibrary.nowPlayingScript(favoriteProperty: $0)
        }

        if raw.hasPrefix("idle") { return "Nothing is playing in Music." }
        let fields = raw.components(separatedBy: "\t")
        guard fields.count >= 8 else { return raw }

        let state = fields[0]
        let verb = state == "playing" ? "Playing" : "\(state.capitalized) on"
        var line = "\(verb) \(fields[1])"
        if !fields[2].isEmpty { line += " by \(fields[2])" }
        if !fields[3].isEmpty { line += " — \(fields[3])" }
        if let elapsed = Double(fields[5]), let total = Double(fields[6]), total > 0 {
            line += " (\(clock(elapsed)) / \(clock(total)))"
        }
        if !fields[7].isEmpty { line += ", from \(fields[7])" }
        if fields[4] == "yes" { line += ". Favorited" }
        return line + "."
    }

    private func clock(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

// MARK: - music_playlists

public struct MusicPlaylistsTool: ToolDefinition {
    public let name = "music_playlists"
    public let description = "List the user's Music playlists with track counts. Call this to resolve a vague request (\"my workout playlist\") to an exact name before calling music_play."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "filter": JSONSchema.string(description: "Only list playlists whose name contains this text."),
        ], required: [])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let filter = (optionalString("filter", from: args) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let selector = filter.isEmpty
            ? "every user playlist"
            : "(every user playlist whose name contains \"\(AppleScriptRunner.escape(filter))\")"

        let raw = try await AppleScriptRunner.runThrowing("""
        tell application "Music"
            set names to {}
            set counts to {}
            try
                set names to (get name of \(selector))
                set counts to (get count of tracks of every track of \(selector))
            end try
            if (count of names) is 0 then return ""
            set lines to ""
            repeat with i from 1 to (count of names)
                set trackTotal to 0
                try
                    set trackTotal to (count of tracks of (first user playlist whose name is (item i of names)))
                end try
                if lines is not "" then set lines to lines & linefeed
                set lines to lines & (item i of names) & tab & (trackTotal as text)
            end repeat
            return lines
        end tell
        """)

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "ok (script executed with no return value)" else {
            return filter.isEmpty ? "No playlists in Music." : "No playlist name contains \"\(filter)\"."
        }
        let listed = trimmed.components(separatedBy: "\n").map { line -> String in
            let parts = line.components(separatedBy: "\t")
            guard parts.count >= 2 else { return "- \(line)" }
            return "- \(parts[0]) (\(parts[1]) tracks)"
        }
        return listed.joined(separator: "\n")
    }
}

// MARK: - music_favorite

public struct MusicFavoriteTool: ToolDefinition {
    public let name = "music_favorite"
    public let description = "Favorite (heart), unfavorite, dislike, or undislike the track Music.app is currently playing. Favorited tracks are what music_play reaches with kind \"favorites\"."

    public var parameters: [String: Any] {
        JSONSchema.object(properties: [
            "action": JSONSchema.enumString(
                description: "What to do with the current track.",
                values: ["favorite", "unfavorite", "dislike", "undislike"]
            ),
        ], required: ["action"])
    }

    public init() {}

    public func execute(arguments: String) async throws -> String {
        let args = try parseArguments(arguments)
        let action = try requiredString("action", from: args).lowercased()

        let assignment: (String) -> String
        let reply: String
        switch action {
        case "favorite": assignment = { "set \($0) of current track to true" }; reply = "Favorited"
        case "unfavorite": assignment = { "set \($0) of current track to false" }; reply = "Unfavorited"
        case "dislike": assignment = { _ in "set disliked of current track to true" }; reply = "Disliked"
        case "undislike": assignment = { _ in "set disliked of current track to false" }; reply = "Undisliked"
        default:
            return "Error: unknown action \"\(action)\"."
        }

        let raw = try await MusicLibrary.runFavoriteAware {
            MusicLibrary.favoriteScript(assignment: assignment($0))
        }

        if raw.hasPrefix("idle") { return "Nothing is playing, so there is no track to \(action)." }
        let fields = raw.components(separatedBy: "\t")
        let title = fields.first ?? ""
        let artist = fields.count > 1 ? fields[1] : ""
        return artist.isEmpty ? "\(reply) \(title)." : "\(reply) \(title) by \(artist)."
    }
}
