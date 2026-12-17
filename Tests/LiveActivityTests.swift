import XCTest
@testable import LyricsApple

final class LiveActivityStateTests: XCTestCase {
    private let track = Track(id: "t", title: "Canzone", artists: ["Artista"], album: "A",
                              duration: 200, artworkURL: nil, spotifyURL: nil)
    private let lyrics = Lyrics(
        lines: [
            LyricLine(id: 0, time: 10, text: "Prima"),
            LyricLine(id: 1, time: 15, text: "Seconda"),
            LyricLine(id: 2, time: 20, text: "Terza"),
        ],
        isSynced: true,
        source: "test"
    )

    private func snapshot(playing: Bool = true) -> PlaybackSnapshot {
        PlaybackSnapshot(track: track, isPlaying: playing, progress: 0, referenceDate: Date())
    }

    func testShowsCurrentAndNextLineAndWaitsForNextStart() throws {
        let result = NowPlayingViewModel.liveActivityState(snapshot: snapshot(), lyricsState: .loaded(lyrics), position: 15.5)
        let state = try XCTUnwrap(result.state)
        XCTAssertEqual(state.currentLine, "Seconda")
        XCTAssertEqual(state.nextLine, "Terza")
        XCTAssertEqual(result.nextChange, 1, accuracy: 0.001) // 4.5 s mancanti, limitato a 1
        let near = NowPlayingViewModel.liveActivityState(snapshot: snapshot(), lyricsState: .loaded(lyrics), position: 19.7)
        XCTAssertEqual(near.nextChange, 0.32, accuracy: 0.001)
    }

    func testScrollingLinesAndKaraokeTimes() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let state = try XCTUnwrap(NowPlayingViewModel.liveActivityState(
            snapshot: snapshot(), lyricsState: .loaded(lyrics), position: 16, now: now
        ).state)
        XCTAssertEqual(state.previousLine, "Prima")
        XCTAssertEqual(state.currentLine, "Seconda")
        XCTAssertEqual(state.nextLine, "Terza")
        XCTAssertEqual(state.afterNextLine, "")
        XCTAssertEqual(state.lineIndex, 1)
        // Il brano è partito 16 s fa: la riga 2 va da 15 a 20 s.
        XCTAssertEqual(try XCTUnwrap(state.lineStart).timeIntervalSince(now), -1, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(state.lineEnd).timeIntervalSince(now), 4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(state.songEnd).timeIntervalSince(now), 184, accuracy: 0.001)

        let paused = try XCTUnwrap(NowPlayingViewModel.liveActivityState(
            snapshot: snapshot(playing: false), lyricsState: .loaded(lyrics), position: 16, now: now
        ).state)
        XCTAssertNil(paused.lineStart)
        XCTAssertNil(paused.songStart)
    }

    func testSmallTimeDifferencesDoNotTriggerUpdates() throws {
        let now = Date()
        let a = try XCTUnwrap(NowPlayingViewModel.liveActivityState(snapshot: snapshot(), lyricsState: .loaded(lyrics), position: 16, now: now).state)
        let b = try XCTUnwrap(NowPlayingViewModel.liveActivityState(snapshot: snapshot(), lyricsState: .loaded(lyrics), position: 16, now: now.addingTimeInterval(0.2)).state)
        XCTAssertTrue(a.isEquivalent(to: b))
        let c = try XCTUnwrap(NowPlayingViewModel.liveActivityState(snapshot: snapshot(), lyricsState: .loaded(lyrics), position: 21, now: now).state)
        XCTAssertFalse(a.isEquivalent(to: c))
    }

    @MainActor
    func testNudgeSyncOffsetRoundsAndClamps() {
        let model = NowPlayingViewModel(auth: SpotifyAuthService())
        let saved = model.syncOffset
        defer { model.syncOffset = saved }
        model.syncOffset = 0.1
        model.nudgeSyncOffset(by: 0.5)
        XCTAssertEqual(model.syncOffset, 0.5, accuracy: 0.001)
        model.syncOffset = 4.75
        model.nudgeSyncOffset(by: 0.5)
        XCTAssertEqual(model.syncOffset, 5, accuracy: 0.001)
    }

    func testSlowResponseKeepsConsistentEstimate() {
        let now = Date()
        let old = PlaybackSnapshot(track: track, isPlaying: true, progress: 60, referenceDate: now.addingTimeInterval(-10))
        // Risposta lenta che porterebbe il testo 3 s indietro: teniamo la stima precedente.
        var lagging = PlaybackSnapshot(track: track, isPlaying: true, progress: 67, referenceDate: now)
        lagging.roundTrip = 6
        XCTAssertEqual(NowPlayingViewModel.reconcile(new: lagging, old: old, now: now), old)
        // Salto vero nel brano: accettato anche se la risposta è lenta.
        var seek = PlaybackSnapshot(track: track, isPlaying: true, progress: 150, referenceDate: now)
        seek.roundTrip = 6
        XCTAssertEqual(NowPlayingViewModel.reconcile(new: seek, old: old, now: now), seek)
        // Risposta veloce: sempre accettata.
        let fast = PlaybackSnapshot(track: track, isPlaying: true, progress: 67, referenceDate: now)
        XCTAssertEqual(NowPlayingViewModel.reconcile(new: fast, old: old, now: now), fast)
    }

    @MainActor
    func testEventLogKeepsNewestFirstAndLimit() {
        let log = EventLog.shared
        let saved = log.entries
        defer { log.clear(); saved.reversed().forEach { log.add($0) } }
        log.clear()
        for i in 0..<(EventLog.limit + 5) { log.add("evento \(i)") }
        XCTAssertEqual(log.entries.count, EventLog.limit)
        XCTAssertTrue(log.entries[0].hasSuffix("evento \(EventLog.limit + 4)"))
    }

    func testMakingSongOffsetFixedDoesNotCountItTwice() {
        let result = NowPlayingViewModel.fixedOffset(adding: -2, to: 0, songOffsets: ["a": -2, "b": -2, "c": 1.5])
        XCTAssertEqual(result.fixed, -2)
        XCTAssertEqual(result.songOffsets, ["c": 1.5], "Chi aveva già −2 ora usa il valore fisso")
        XCTAssertEqual(NowPlayingViewModel.fixedOffset(adding: -2, to: -4, songOffsets: [:]).fixed, -5, "Limite di 5 secondi")
    }

    @MainActor
    func testFixedOffsetAndScopeAreRemembered() {
        let model = NowPlayingViewModel(auth: SpotifyAuthService())
        let saved = (model.syncOffset, model.nudgeAllSongs)
        defer { (model.syncOffset, model.nudgeAllSongs) = saved }
        model.nudgeAllSongs = true
        model.syncOffset = 0
        for _ in 0..<4 { model.nudgeSyncOffset(by: -0.5) }
        let reopened = NowPlayingViewModel(auth: SpotifyAuthService())
        XCTAssertEqual(reopened.syncOffset, -2)
        XCTAssertTrue(reopened.nudgeAllSongs)
    }

    // MARK: Righe a coppie a iPhone bloccato

    private let fastLines = [
        LyricLine(id: 0, time: 10, text: "Uno"),
        LyricLine(id: 1, time: 12, text: "Due"),
        LyricLine(id: 2, time: 14, text: "Tre"),
        LyricLine(id: 3, time: 20, text: "Quattro"),
        LyricLine(id: 4, time: 22, text: ""),
        LyricLine(id: 5, time: 24, text: String(repeating: "lunga ", count: 10)),
        LyricLine(id: 6, time: 25, text: "Fine"),
    ]

    func testFastLinesArePairedConsistently() {
        func group(_ index: Int, hold: TimeInterval = 4) -> ClosedRange<Int> {
            NowPlayingViewModel.lineGroup(containing: index, in: fastLines, minHold: hold)
        }
        XCTAssertEqual(group(0), 0...1)
        XCTAssertEqual(group(1), 0...1, "La seconda riga resta nella stessa coppia")
        XCTAssertEqual(group(2), 2...2, "La successiva arriva dopo 6 secondi")
        XCTAssertEqual(group(3), 3...3, "Le pause strumentali non si accoppiano")
        XCTAssertEqual(group(5), 5...5, "Le righe lunghe non si accoppiano")
        XCTAssertEqual(group(0, hold: 0), 0...0, "Con l'app aperta, una riga alla volta")
    }

    func testPairedStateShowsBothLinesUntilTheNextOne() throws {
        let fast = Lyrics(lines: fastLines, isSynced: true, source: "test")
        let now = Date()
        func state(at position: TimeInterval) throws -> LyricsActivityAttributes.ContentState {
            try XCTUnwrap(NowPlayingViewModel.liveActivityState(
                snapshot: snapshot(), lyricsState: .loaded(fast), position: position,
                now: now.addingTimeInterval(position), minHold: 4
            ).state)
        }
        let first = try state(at: 10.5)
        XCTAssertEqual(first.currentLine, "Uno\nDue")
        XCTAssertEqual(first.nextLine, "Tre")
        XCTAssertEqual(first.lineEnd?.timeIntervalSince(now) ?? 0, 14, accuracy: 0.01)
        XCTAssertTrue(try state(at: 12.5).isEquivalent(to: first), "A metà coppia non serve un altro aggiornamento")
        XCTAssertEqual(try state(at: 14.5).currentLine, "Tre")
    }

    func testWaitingStateExplainsSpotifyLimit() {
        let now = Date()
        XCTAssertTrue(NowPlayingViewModel.waitingState(blockedUntil: .distantPast, now: now).currentLine.contains("attesa"))
        XCTAssertTrue(NowPlayingViewModel.waitingState(blockedUntil: now.addingTimeInterval(900), now: now).currentLine.contains("Limite"))
    }

    @MainActor
    func testShortcutNeedsSpotifyLogin() async {
        let auth = SpotifyAuthService()
        guard !auth.isAuthorized else { return }
        do {
            try await NowPlayingViewModel(auth: auth).startFromShortcut()
            XCTFail("Senza accesso a Spotify il comando deve fallire")
        } catch {
            XCTAssertEqual(error as? StartLyricsError, .notSignedIn)
        }
    }

    func testExpiryReminderAvoidsNight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Rome"))
        func date(_ day: Int, _ hour: Int) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour)))
        }
        XCTAssertEqual(InstallExpiry.reminderDate(for: try date(20, 18), calendar: calendar), try date(19, 18))
        XCTAssertEqual(InstallExpiry.reminderDate(for: try date(20, 4), calendar: calendar), try date(18, 20))
    }

    func testBeforeFirstLineShowsMusicNote() throws {
        let state = try XCTUnwrap(NowPlayingViewModel.liveActivityState(snapshot: snapshot(), lyricsState: .loaded(lyrics), position: 2).state)
        XCTAssertEqual(state.currentLine, "♪")
        XCTAssertEqual(state.nextLine, "Prima")
    }

    func testStatusMessages() throws {
        let missing = try XCTUnwrap(NowPlayingViewModel.liveActivityState(snapshot: snapshot(), lyricsState: .notFound, position: 0).state)
        XCTAssertEqual(missing.currentLine, "Testo non disponibile")
        XCTAssertFalse(missing.hasLyrics)
    }
}
