import XCTest
@testable import MetamorphiaExecutors
import MetamorphiaAgentKit

/// The music tools generate AppleScript by string assembly, and AppleScript
/// resolves terminology at compile time — a mistyped property or a mismatched
/// `end` is a hard compile failure that only shows up when the user asks for a
/// song. `osacompile` reads Music.app's dictionary straight from the bundle
/// without launching it, so every generated variant can be checked here.
final class MusicToolsTests: XCTestCase {

    // MARK: - Script compilation

    private func assertCompiles(_ script: String, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-\(UUID().uuidString).applescript")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return XCTFail("could not stage \(label): \(error)", file: file, line: line)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        process.arguments = ["-o", "/dev/null", url.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = Pipe()
        do {
            try process.run()
        } catch {
            return XCTFail("could not run osacompile: \(error)", file: file, line: line)
        }
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        XCTAssertEqual(
            process.terminationStatus, 0,
            "\(label) does not compile: \(String(data: errorData, encoding: .utf8) ?? "")",
            file: file, line: line
        )
    }

    func testEveryPlayScriptVariantCompiles() {
        let kinds: [MusicSelection] = [
            .auto, .song, .album, .artist, .playlist, .genre, .favorites, .library,
        ]
        for kind in kinds {
            for favoriteProperty in ["favorited", "loved"] {
                for shuffle in [true, false] {
                    let script = MusicLibrary.playScript(
                        query: "Rumours",
                        kind: kind,
                        shuffle: shuffle,
                        favoriteProperty: favoriteProperty
                    )
                    assertCompiles(script, "music_play kind=\(kind.rawValue) fav=\(favoriteProperty) shuffle=\(shuffle)")
                }
            }
        }
    }

    func testEveryTransportBodyCompiles() {
        let bodies = [
            "play", "pause", "playpause", "next track", "previous track", "stop",
            "set shuffle enabled to true", "set shuffle enabled to false",
            "set song repeat to off", "set song repeat to one", "set song repeat to all",
            "set mute to true", "set mute to false", "set sound volume to 50",
        ]
        for body in bodies {
            assertCompiles(MusicLibrary.controlScript(body: body), "music_control \"\(body)\"")
        }
    }

    func testNowPlayingAndFavoriteScriptsCompile() {
        for favoriteProperty in ["favorited", "loved"] {
            assertCompiles(
                MusicLibrary.nowPlayingScript(favoriteProperty: favoriteProperty),
                "music_now_playing fav=\(favoriteProperty)"
            )
            for assignment in [
                "set \(favoriteProperty) of current track to true",
                "set \(favoriteProperty) of current track to false",
                "set disliked of current track to true",
                "set disliked of current track to false",
            ] {
                assertCompiles(
                    MusicLibrary.favoriteScript(assignment: assignment),
                    "music_favorite \"\(assignment)\""
                )
            }
        }
    }

    func testPlaylistsScriptCompilesFilteredAndUnfiltered() {
        assertCompiles(MusicLibrary.playlistsScript(filter: ""), "music_playlists unfiltered")
        assertCompiles(MusicLibrary.playlistsScript(filter: "work \"out\""), "music_playlists filtered")
    }

    /// A title with a quote or a backslash must not break out of the AppleScript
    /// string literal it is interpolated into.
    func testQuotedQueryStaysInsideItsLiteral() {
        let script = MusicLibrary.playScript(
            query: "Rock \"n\" Roll \\ Suicide",
            kind: .album,
            shuffle: false,
            favoriteProperty: "favorited"
        )
        assertCompiles(script, "music_play with quotes in the query")
    }

    // MARK: - Reply formatting

    func testDescribeReportsWhatWasPlayed() {
        XCTAssertEqual(
            MusicLibrary.describe("song\tDreams\tFleetwood Mac\t1", query: "dreams", shuffle: false),
            "Playing Dreams by Fleetwood Mac."
        )
        XCTAssertEqual(
            MusicLibrary.describe("album\tRumours\tFleetwood Mac\t11", query: "rumours", shuffle: false),
            "Playing the album Rumours by Fleetwood Mac — 11 track(s)."
        )
        XCTAssertEqual(
            MusicLibrary.describe("favorites\t\t\t42", query: "", shuffle: true),
            "Playing 42 favorite track(s) on shuffle."
        )
        XCTAssertEqual(
            MusicLibrary.describe("playlist\tFocus\t\t18", query: "focus", shuffle: false),
            "Playing the playlist Focus — 18 track(s)."
        )
    }

    func testDescribeReportsAMissWithoutClaimingSuccess() {
        XCTAssertEqual(
            MusicLibrary.describe("none", query: "nonexistent album", shuffle: false),
            "Nothing in the Music library matched \"nonexistent album\"."
        )
    }

    // MARK: - Argument handling

    func testPlayRequiresAQueryForKindsThatNameSomething() async throws {
        let result = try await MusicPlayTool().execute(arguments: #"{"kind":"album"}"#)
        XCTAssertTrue(result.hasPrefix("Error:"), "expected a refusal, got: \(result)")
    }

    func testControlRejectsVolumeWithoutALevel() async throws {
        let result = try await MusicControlTool().execute(arguments: #"{"action":"volume"}"#)
        XCTAssertTrue(result.hasPrefix("Error:"), "expected a refusal, got: \(result)")
    }

    func testControlRejectsAnUnknownAction() async throws {
        let result = try await MusicControlTool().execute(arguments: #"{"action":"teleport"}"#)
        XCTAssertTrue(result.hasPrefix("Error:"), "expected a refusal, got: \(result)")
    }

    func testToolsAdvertiseTheirSchemas() {
        let tools: [any ToolDefinition] = [
            MusicPlayTool(), MusicControlTool(), MusicNowPlayingTool(),
            MusicPlaylistsTool(), MusicFavoriteTool(),
        ]
        for tool in tools {
            XCTAssertFalse(tool.name.isEmpty)
            XCTAssertFalse(tool.description.isEmpty)
            XCTAssertEqual(tool.parameters["type"] as? String, "object", "\(tool.name) is not an object schema")
        }
    }
}
