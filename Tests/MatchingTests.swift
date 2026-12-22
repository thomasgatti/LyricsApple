import XCTest
@testable import LyricsApple

final class TitleCleanerTests: XCTestCase {
    func testRemovesRemasterSuffix() {
        XCTAssertEqual(TitleCleaner.clean("Bohemian Rhapsody - Remastered 2011"), "Bohemian Rhapsody")
    }

    func testRemovesFeaturing() {
        XCTAssertEqual(TitleCleaner.clean("Song Name (feat. Someone)"), "Song Name")
        XCTAssertEqual(TitleCleaner.clean("Song Name [ft. Someone]"), "Song Name")
    }

    func testKeepsMeaningfulDashTitles() {
        XCTAssertEqual(TitleCleaner.clean("Hold On - We're Going Home"), "Hold On - We're Going Home")
    }

    func testKeyIgnoresApostropheStyle() {
        XCTAssertEqual(TitleCleaner.key("Perdere l’amore"), TitleCleaner.key("Perdere l'amore"))
    }

    func testNormalizeIgnoresCaseAccentsAndLeadingThe() {
        XCTAssertEqual(TitleCleaner.normalize("The Beatles"), "beatles")
        XCTAssertEqual(TitleCleaner.normalize("Mån"), "man")
    }
}

final class LRCLIBMatchingTests: XCTestCase {
    private let query = LyricsQuery(title: "Song - Remastered", artist: "Artist", album: "Album", duration: 200)

    private func record(id: Int, artist: String = "Artist", title: String = "Song", duration: Double = 200,
                        synced: String? = nil, plain: String? = nil) -> LRCLIBProvider.Record {
        LRCLIBProvider.Record(id: id, trackName: title, artistName: artist, albumName: "Album", duration: duration,
                              instrumental: false, plainLyrics: plain, syncedLyrics: synced)
    }

    func testPrefersSyncedLyrics() {
        let best = LRCLIBProvider.bestMatch(in: [
            record(id: 1, plain: "plain"),
            record(id: 2, synced: "[00:01.00]x"),
        ], for: query)
        XCTAssertEqual(best?.id, 2)
    }

    func testRejectsWrongArtistAndDuration() {
        XCTAssertNil(LRCLIBProvider.bestMatch(in: [
            record(id: 1, artist: "Someone Else", synced: "[00:01.00]x"),
            record(id: 2, duration: 260, synced: "[00:01.00]x"),
        ], for: query))
    }

    /// Caso vero: molte versioni della stessa canzone, alcune con tempi sbagliati.
    func testMajorityTimingWins() {
        func lrc(_ start: String, _ end: String) -> String { "[\(start)]prima\n[\(end)]ultima" }
        let records = [
            record(id: 1, synced: lrc("00:33.10", "03:10.00")),
            record(id: 2, synced: lrc("00:17.50", "03:00.00")),
            record(id: 3, duration: 201, synced: lrc("00:17.60", "03:00.20")),
            record(id: 4, duration: 199, synced: lrc("00:17.40", "02:59.90")),
        ]
        XCTAssertEqual(LRCLIBProvider.bestMatch(in: records, for: query)?.id, 2)

        let versions = LRCLIBProvider.distinctVersions(in: records, for: query)
        XCTAssertEqual(versions.map(\.id), [2, 1], "Una voce per ogni gruppo di tempi")
        XCTAssertEqual(versions.map(\.votes), [3, 1])
        XCTAssertEqual(versions[0].summary, "Parte a 0:17,5")
    }

    func testRejectsAnotherSongOfTheSameArtist() {
        XCTAssertNil(LRCLIBProvider.bestMatch(in: [record(id: 1, title: "Altra canzone", synced: "[00:01.00]x")], for: query))
    }

    func testChosenVersionIsSaved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = try XCTUnwrap(LRCLIBProvider.result(from: record(id: 1, synced: "[00:01.00]x")))
        LyricsCache(directory: directory).save(result, trackID: "abc")
        XCTAssertEqual(LyricsCache(directory: directory).load(trackID: "abc"), result)
    }

    func testRecordWithoutTextIsNotAResult() {
        XCTAssertNil(LRCLIBProvider.result(from: record(id: 1)))
    }
}
