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

import Foundation

/// Local matcher for Music.app.
///
/// Two paths:
///
///   Transport — exact keywords, run as AppleScript inline:
///     pause / play / resume / next / previous / prev / skip / shuffle
///     "what's playing" / "music volume X%"
///
///   Library — "play the album X", "play my workout playlist", "play my
///     favorites", "shuffle Radiohead" — parsed here and dispatched through
///     `music_play` on the shared `ToolRegistry`, the same tool the LLM calls.
///     Falls through to the LLM whenever the phrasing is ambiguous, the
///     registry is not bootstrapped yet, or the library has no match — so a
///     request the library can't satisfy still reaches the web or Spotify.
enum MusicLocalMatcher {

    static func handle(_ normalized: String) async -> LocalCommandHit? {
        if let hit = await handleTransport(normalized) { return hit }
        if let hit = await handleFavoriting(normalized) { return hit }
        if let hit = await handleLibrary(normalized) { return hit }
        return nil
    }

    // MARK: - Transport

    private static func handleTransport(_ normalized: String) async -> LocalCommandHit? {
        guard let (script, reply) = command(for: normalized) else { return nil }

        let start = Date()
        // AppleScript is synchronous and can block; run off MainActor.
        let result = await Task.detached(priority: .userInitiated) {
            LocalCommandHelpers.runAppleScript(script)
        }.value

        // nil result means script failed (app not running, permission denied, etc.)
        guard let result else { return nil }

        let elapsed = Date().timeIntervalSince(start)
        return LocalCommandHit(
            matcherName: "music",
            message: reply.isEmpty ? result : reply,
            arguments: "command=\"\(normalized)\"",
            elapsed: elapsed
        )
    }

    /// Returns (appleScriptSource, userFacingReply) or nil if not a transport
    /// command. An empty reply means "use whatever the script returned".
    private static func command(for s: String) -> (String, String)? {
        switch s {
        case "pause", "pause music", "pause the music":
            return (musicScript("pause"), "Music paused.")
        case "play", "resume", "play music", "resume music", "continue music":
            return (musicScript("play"), "Music playing.")
        case "next", "next song", "next track", "skip", "skip song":
            return (musicScript("next track"), "Skipped to next track.")
        case "previous", "previous song", "previous track", "prev", "prev song", "back":
            return (musicScript("previous track"), "Went to previous track.")
        case "shuffle", "shuffle music", "toggle shuffle":
            return (toggleShuffleScript(), "Shuffle toggled.")
        case "what's playing", "whats playing", "what is playing",
             "what song is playing", "what's the song", "whats the song":
            return (nowPlayingScript(), "")  // reply filled in from script result
        default:
            break
        }

        // "music volume 50%", "music volume 80"
        if s.hasPrefix("music volume ") || s.hasPrefix("set music volume ") {
            let tail = s.hasPrefix("music volume ") ?
                String(s.dropFirst("music volume ".count)) :
                String(s.dropFirst("set music volume ".count))
            let digits = tail.filter { $0.isNumber }
            if let vol = Int(digits), vol >= 0, vol <= 100 {
                return (setVolumeScript(vol), "Music volume set to \(vol)%.")
            }
        }

        return nil
    }

    // MARK: - Library

    private struct Request {
        let kind: String
        let query: String
        let shuffle: Bool
    }

    private static func handleLibrary(_ normalized: String) async -> LocalCommandHit? {
        guard let registry = LocalCommandPipeline.registry,
              let request = request(for: normalized) else { return nil }

        var arguments: [String: Any] = ["kind": request.kind, "shuffle": request.shuffle]
        if !request.query.isEmpty { arguments["query"] = request.query }
        guard let data = try? JSONSerialization.data(withJSONObject: arguments),
              let json = String(data: data, encoding: .utf8) else { return nil }

        let start = Date()
        let message: String
        do {
            message = try await registry.executeDirectly(toolName: "music_play", arguments: json)
        } catch {
            return nil
        }

        // No library match is not a local answer — let the LLM try the web,
        // Spotify, or ask what the user meant.
        guard !message.hasPrefix("Nothing in the Music library"),
              !message.hasPrefix("Error:") else { return nil }

        return LocalCommandHit(
            matcherName: "music",
            message: message,
            arguments: json,
            elapsed: Date().timeIntervalSince(start)
        )
    }

    /// Media words that mean the user wants something other than their Music
    /// library. Matching these locally would strand a YouTube or Spotify
    /// request in Music.app, so they fall through untouched.
    private static let foreignMedia = [
        "video", "youtube", "spotify", "podcast", "netflix", "movie",
        "trailer", "episode", "audiobook", "soundcloud", "radio",
    ]

    private static func request(for s: String) -> Request? {
        var shuffle = false
        var text: String

        if let tail = s.dropPrefix("shuffle ") {
            shuffle = true
            text = tail.dropPrefix("play ") ?? tail
        } else if let tail = s.dropPrefix("play ") {
            if let shuffled = tail.dropPrefix("shuffle ") {
                shuffle = true
                text = shuffled
            } else {
                text = tail
            }
        } else {
            return nil
        }

        // Long sentences are requests with conditions attached; those belong to
        // the LLM, not to a prefix match.
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count <= 8 else { return nil }
        // Whole words only — "radiohead" is not a radio request.
        guard !words.contains(where: { foreignMedia.contains($0) }) else { return nil }

        // "my"/"the" are safe to strip even off a band name — `music_play`
        // falls back to a substring match, so "chemical romance" still finds
        // My Chemical Romance.
        text = strippedFillers(text, ["some ", "me ", "my ", "the "])
        guard !text.isEmpty else { return nil }

        // Whole collections, named rather than described.
        let favorites = [
            "favorites", "favourites", "favorite songs", "favourite songs",
            "favorite music", "favourite music", "favorite tracks",
            "liked songs", "loved songs", "hearted songs",
        ]
        if favorites.contains(text) { return Request(kind: "favorites", query: "", shuffle: shuffle) }

        let wholeLibrary = [
            "library", "music", "everything", "all music", "all songs",
            "all my music", "whole library", "entire library",
        ]
        if wholeLibrary.contains(text) { return Request(kind: "library", query: "", shuffle: shuffle) }

        // "play album Rumours", "play playlist Focus", "play songs by Sade"
        let leading: [(String, String)] = [
            ("album ", "album"), ("playlist ", "playlist"), ("artist ", "artist"),
            ("genre ", "genre"), ("songs by ", "artist"), ("music by ", "artist"),
            ("tracks by ", "artist"), ("anything by ", "artist"),
            ("something by ", "artist"), ("song ", "song"),
        ]
        for (prefix, kind) in leading {
            if let tail = text.dropPrefix(prefix) {
                let query = strippedFillers(tail, ["the ", "my "])
                return query.isEmpty ? nil : Request(kind: kind, query: query, shuffle: shuffle)
            }
        }

        // "play the Rumours album", "play my Focus playlist"
        let trailing: [(String, String)] = [
            (" album", "album"), (" playlist", "playlist"), (" songs", "artist"),
        ]
        for (suffix, kind) in trailing {
            if text.hasSuffix(suffix) {
                let query = String(text.dropLast(suffix.count))
                    .trimmingCharacters(in: .whitespaces)
                return query.isEmpty ? nil : Request(kind: kind, query: query, shuffle: shuffle)
            }
        }

        // "play bohemian rhapsody by queen" — the title alone is the better
        // library query; `auto` still falls back to artist and album.
        if let range = text.range(of: " by ") {
            let title = String(text[text.startIndex..<range.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { return Request(kind: "auto", query: title, shuffle: shuffle) }
        }

        return Request(kind: "auto", query: text, shuffle: shuffle)
    }

    /// Strips leading fillers until none apply, so "me some jazz" reduces all
    /// the way to "jazz" regardless of the order they were written in.
    private static func strippedFillers(_ text: String, _ fillers: [String]) -> String {
        var result = text
        var changed = true
        while changed {
            changed = false
            for filler in fillers where result.hasPrefix(filler) {
                result = String(result.dropFirst(filler.count))
                changed = true
            }
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: " .!,"))
    }

    // MARK: - Favoriting

    private static func handleFavoriting(_ s: String) async -> LocalCommandHit? {
        let favorite = [
            "favorite this song", "favourite this song", "favorite this track",
            "love this song", "love this track", "heart this song", "like this song",
        ]
        let unfavorite = [
            "unfavorite this song", "unfavourite this song",
            "unlove this song", "unheart this song",
        ]
        let action: String
        if favorite.contains(s) {
            action = "favorite"
        } else if unfavorite.contains(s) {
            action = "unfavorite"
        } else {
            return nil
        }

        guard let registry = LocalCommandPipeline.registry else { return nil }
        let start = Date()
        let arguments = "{\"action\":\"\(action)\"}"
        guard let message = try? await registry.executeDirectly(
            toolName: "music_favorite",
            arguments: arguments
        ), !message.hasPrefix("Error:") else { return nil }

        return LocalCommandHit(
            matcherName: "music",
            message: message,
            arguments: arguments,
            elapsed: Date().timeIntervalSince(start)
        )
    }

    // MARK: - AppleScript builders

    private static func musicScript(_ cmd: String) -> String {
        """
        tell application "Music"
            \(cmd)
        end tell
        """
    }

    private static func toggleShuffleScript() -> String {
        """
        tell application "Music"
            set shuffle enabled to not shuffle enabled
        end tell
        """
    }

    private static func nowPlayingScript() -> String {
        """
        tell application "Music"
            if player state is playing then
                set t to name of current track
                set a to artist of current track
                return a & " — " & t
            else
                return "Nothing is playing."
            end if
        end tell
        """
    }

    private static func setVolumeScript(_ volume: Int) -> String {
        """
        tell application "Music"
            set sound volume to \(volume)
        end tell
        """
    }
}

private extension String {
    /// The remainder after `prefix`, or nil when the string does not start with it.
    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
