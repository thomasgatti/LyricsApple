import Foundation
import Observation
import UIKit

/// Cuore dell'app: interroga Spotify, rileva il cambio di brano, carica i testi e calcola la riga corrente.
@MainActor
@Observable
final class NowPlayingViewModel {
    enum PlaybackState: Equatable {
        case loading
        case nothingPlaying
        case playing(PlaybackSnapshot)
    }

    enum LyricsState: Equatable {
        case idle
        case loading
        case loaded(Lyrics)
        case instrumental
        case notFound
        case failed(String)
    }

    private enum Keys {
        static let syncOffset = "syncOffset"
        static let nudgeAllSongs = "nudgeAllSongs"
        static let keepScreenOn = "keepScreenOn"
        static let showLiveActivity = "showLiveActivity"
        static let liveActivityLead = "liveActivityLead"
        static let lockedUpdateInterval = "lockedUpdateInterval"
        static let widgetUpdatesInBackground = "widgetUpdatesInBackground"
    }

    /// Anticipo predefinito per schermata di blocco e CarPlay: copre il tempo che iOS impiega a ridisegnarle.
    static let defaultLiveActivityLead: TimeInterval = 0.5

    private(set) var playback: PlaybackState = .loading
    private(set) var lyricsState: LyricsState = .idle
    /// Avviso non bloccante (offline, limiti di richieste, ...).
    private(set) var bannerMessage: String?

    /// Correzione fissa, valida per tutte le canzoni (positivo = il testo scorre prima).
    /// Serve quando è l'audio ad arrivare tardi: CarPlay senza fili, casse Bluetooth...
    var syncOffset: TimeInterval {
        didSet {
            UserDefaults.standard.set(syncOffset, forKey: Keys.syncOffset)
            widgetPublisher.invalidate()
        }
    }

    /// I tasti − e + del player cambiano la correzione fissa (`true`) o solo quella della canzone in corso.
    var nudgeAllSongs: Bool {
        didSet { UserDefaults.standard.set(nudgeAllSongs, forKey: Keys.nudgeAllSongs) }
    }

    var keepScreenOn: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenOn, forKey: Keys.keepScreenOn)
            applyIdleTimer()
        }
    }

    /// Live Activity con la riga corrente: schermata di blocco, Dynamic Island e CarPlay (iOS 26).
    var showLiveActivity: Bool {
        didSet {
            UserDefaults.standard.set(showLiveActivity, forKey: Keys.showLiveActivity)
            if !showLiveActivity {
                liveActivity.end()
                keepAlive.stop()
            } else if !isInBackground, auth.isAuthorized {
                keepAlive.start()
            }
        }
    }

    /// Se `false` (predefinito) il widget viene ricaricato solo con Lyrics aperta: in sottofondo
    /// lasciamo a iOS tutta la "capacità" per la Live Activity.
    var widgetUpdatesInBackground: Bool {
        didSet { UserDefaults.standard.set(widgetUpdatesInBackground, forKey: Keys.widgetUpdatesInBackground) }
    }

    /// Secondi di anticipo in più, solo per schermata di blocco e CarPlay (che si aggiornano con un po' di ritardo).
    var liveActivityLead: TimeInterval {
        didSet { UserDefaults.standard.set(liveActivityLead, forKey: Keys.liveActivityLead) }
    }

    /// Secondi minimi tra due aggiornamenti della Live Activity a iPhone bloccato o in un'altra app.
    /// Più basso = più fluido, ma se iOS riceve troppi aggiornamenti smette di applicarli.
    var lockedUpdateInterval: TimeInterval {
        didSet {
            UserDefaults.standard.set(lockedUpdateInterval, forKey: Keys.lockedUpdateInterval)
            liveActivity.backgroundMinInterval = lockedUpdateInterval
        }
    }

    @ObservationIgnored private let liveActivity = LiveActivityController()
    @ObservationIgnored private let widgetPublisher = WidgetPublisher()
    @ObservationIgnored private let keepAlive = BackgroundKeepAlive()
    @ObservationIgnored private var isInBackground = false
    /// Da quando la musica è ferma (in pausa o assente).
    @ObservationIgnored private var idleSince: Date?
    @ObservationIgnored private var lineTask: Task<Void, Never>?
    @ObservationIgnored private let auth: SpotifyAuthService
    @ObservationIgnored private let api: SpotifyAPIClient
    @ObservationIgnored private let lyricsService: LyricsService
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsTask: Task<Void, Never>?
    @ObservationIgnored private var currentTrackID: String?
    /// Prossime canzoni della coda di Spotify con i testi già scaricati (per il widget).
    @ObservationIgnored private var upcoming: [UpcomingSong] = []
    @ObservationIgnored private var queueTask: Task<Void, Never>?
    @ObservationIgnored private var lastQueueRefresh = Date.distantPast
    static let queueRefreshInterval: TimeInterval = 60
    /// Dopo questo tempo senza musica (niente in riproduzione o in pausa), in sottofondo ci fermiamo.
    static let idleLimit: TimeInterval = 600
    /// Spotify ci ha chiesto di aspettare fino a questo momento: prima non mandiamo altre richieste.
    @ObservationIgnored private var blockedUntil = Date.distantPast
    @ObservationIgnored private var queueBlockedUntil = Date.distantPast
    @ObservationIgnored private var consecutiveErrors = 0
    @ObservationIgnored private var lastSuccessfulPoll: Date?

    init(auth: SpotifyAuthService, lyricsProvider: any LyricsProvider = LRCLIBProvider()) {
        self.auth = auth
        self.api = SpotifyAPIClient(auth: auth)
        self.lyricsService = LyricsService(provider: lyricsProvider, cache: LyricsCache())
        let defaults = UserDefaults.standard
        self.syncOffset = defaults.double(forKey: Keys.syncOffset)
        self.nudgeAllSongs = defaults.bool(forKey: Keys.nudgeAllSongs)
        self.keepScreenOn = defaults.object(forKey: Keys.keepScreenOn) as? Bool ?? true
        self.showLiveActivity = defaults.object(forKey: Keys.showLiveActivity) as? Bool ?? true
        self.liveActivityLead = defaults.object(forKey: Keys.liveActivityLead) as? Double ?? Self.defaultLiveActivityLead
        self.widgetUpdatesInBackground = defaults.object(forKey: Keys.widgetUpdatesInBackground) as? Bool ?? false
        self.lockedUpdateInterval = defaults.object(forKey: Keys.lockedUpdateInterval) as? Double
            ?? LiveActivityController.defaultBackgroundMinInterval
        liveActivity.backgroundMinInterval = lockedUpdateInterval
    }

    /// Tasti rapidi nella schermata del testo: sposta l'anticipo di `delta` secondi (limitato a ±5 s).
    /// Vale per tutte le canzoni o solo per quella in corso (lo stesso testo su LRCLIB può essere sfasato
    /// rispetto alla versione su Spotify), secondo `nudgeAllSongs`. In entrambi i casi viene ricordata.
    func nudgeSyncOffset(by delta: TimeInterval) {
        if !nudgeAllSongs, let id = currentTrack?.id {
            setSongOffset(Self.clampedOffset(songOffset + delta), for: id)
        } else {
            syncOffset = Self.clampedOffset(syncOffset + delta)
        }
    }

    nonisolated static func clampedOffset(_ value: TimeInterval) -> TimeInterval {
        min(5, max(-5, (value * 4).rounded() / 4)) // passi di 0,25 s
    }

    /// Correzioni ricordate per singola canzone (ID Spotify → secondi).
    private(set) var songOffsets: [String: TimeInterval] =
        UserDefaults.standard.dictionary(forKey: "songOffsets") as? [String: TimeInterval] ?? [:]

    /// Correzione della canzone in riproduzione (0 se non impostata).
    var songOffset: TimeInterval {
        currentTrack.flatMap { songOffsets[$0.id] } ?? 0
    }

    func resetSongOffset() {
        if let id = currentTrack?.id { setSongOffset(0, for: id) }
    }

    /// Trasforma la correzione della canzone in corso nella correzione fissa per tutte.
    func makeSongOffsetFixed() {
        guard songOffset != 0 else { return }
        let result = Self.fixedOffset(adding: songOffset, to: syncOffset, songOffsets: songOffsets)
        songOffsets = result.songOffsets
        UserDefaults.standard.set(songOffsets, forKey: "songOffsets")
        syncOffset = result.fixed
        nudgeAllSongs = true
    }

    /// Le canzoni con la stessa identica correzione la perdono: adesso è compresa in quella fissa,
    /// altrimenti verrebbe contata due volte.
    nonisolated static func fixedOffset(
        adding value: TimeInterval, to fixed: TimeInterval, songOffsets: [String: TimeInterval]
    ) -> (fixed: TimeInterval, songOffsets: [String: TimeInterval]) {
        (clampedOffset(fixed + value), songOffsets.filter { abs($0.value - value) > 0.01 })
    }

    func clearSongOffsets() {
        songOffsets = [:]
        UserDefaults.standard.set(songOffsets, forKey: "songOffsets")
        widgetPublisher.invalidate()
    }

    private func setSongOffset(_ value: TimeInterval, for id: String) {
        songOffsets[id] = value == 0 ? nil : value
        UserDefaults.standard.set(songOffsets, forKey: "songOffsets")
        widgetPublisher.invalidate()
    }

    // MARK: - Stato derivato

    var snapshot: PlaybackSnapshot? {
        if case .playing(let snapshot) = playback { return snapshot }
        return nil
    }

    var currentTrack: Track? { snapshot?.track }
    var lyricsSourceName: String { lyricsService.sourceName }

    func playbackPosition(at date: Date) -> TimeInterval {
        (snapshot?.estimatedProgress(at: date) ?? 0) + syncOffset + songOffset
    }

    func currentLineIndex(at date: Date) -> Int? {
        guard case .loaded(let lyrics) = lyricsState else { return nil }
        return lyrics.lineIndex(at: playbackPosition(at: date))
    }

    // MARK: - Ciclo di aggiornamento

    func start() {
        guard pollTask == nil, auth.isAuthorized else { return }
        pollTask = Task { [weak self] in
            await self?.pollLoop()
        }
        lineTask = Task { [weak self] in
            await self?.lineLoop()
        }
        applyIdleTimer()
    }

    /// L'app torna in primo piano: riparte il controllo su Spotify e (con la Live Activity) l'audio silenzioso.
    func enterForeground() {
        if isInBackground { EventLog.shared.add("Lyrics aperta") }
        isInBackground = false
        liveActivity.allowStartNow()
        idleSince = nil
        // L'audio silenzioso va avviato ORA, ad app aperta: iOS spesso non permette di avviarlo
        // quando l'app è già passata in background, e in quel caso Lyrics verrebbe sospesa
        // (Live Activity ferma su una riga). È un audio "mixWithOthers": non disturba Spotify.
        if showLiveActivity, auth.isAuthorized {
            keepAlive.start()
        } else {
            keepAlive.stop()
        }
        // Le richieste di aggiornamento fatte in background iOS può rimandarle o ignorarle:
        // appena l'app è aperta ricarichiamo comunque il widget.
        widgetPublisher.invalidate()
        start()
        if currentTrackID != nil { refreshQueue() } // la coda può essere cambiata mentre eravamo chiusi
        applyIdleTimer()
    }

    /// Comando "Avvia testo" (Comandi Rapidi, per esempio quando si collega CarPlay): Lyrics parte
    /// in sottofondo. iOS permette di creare la Live Activity solo mentre il comando è in esecuzione,
    /// quindi la mostriamo subito, anche se la musica non è ancora partita.
    func startFromShortcut() async throws {
        guard auth.isAuthorized else { throw StartLyricsError.notSignedIn }
        guard liveActivity.isAllowedBySystem else { throw StartLyricsError.activitiesDisabled }
        EventLog.shared.add("Avviata da Comandi Rapidi")
        if UIApplication.shared.applicationState != .active { isInBackground = true }
        if !showLiveActivity { showLiveActivity = true }
        keepAlive.start()
        guard keepAlive.isRunning else { throw StartLyricsError.audioFailed }
        idleSince = nil
        liveActivity.allowStartNow()
        start()
        _ = refreshLiveActivity(now: Date())
        // Diamo il tempo alla prima risposta di Spotify (al massimo 6 secondi).
        for _ in 0..<30 where playback == .loading {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    // MARK: - Diagnostica (Impostazioni)

    /// Ultima volta che, con l'app in background, abbiamo chiesto a Spotify cosa suona.
    private(set) var lastBackgroundPoll: Date?
    var keepAliveRestarts: Int { keepAlive.restartCount }
    var appGroupName: String? { widgetPublisher.isAvailable ? AppGroup.identifier : nil }
    var lastWidgetReload: Date? { widgetPublisher.lastReload }
    var liveActivityLastUpdate: Date? { liveActivity.lastUpdate }
    var liveActivityBackground: String {
        "\(liveActivity.backgroundUpdates) · ultimo \(Self.clock(liveActivity.lastBackgroundUpdate))"
    }
    var widgetBackground: String {
        "\(widgetPublisher.backgroundReloads) · ultima \(Self.clock(widgetPublisher.lastBackgroundReload))"
    }
    private static func clock(_ date: Date?) -> String {
        date?.formatted(date: .omitted, time: .standard) ?? "—"
    }
    var liveActivityError: String? { liveActivity.lastError }
    var liveActivitySummary: String {
        "\(liveActivity.stateDescription) · \(liveActivity.systemActivityCount) sul sistema"
    }

    /// iPhone bloccato o app in background: con la Live Activity attiva continuiamo a seguire il testo.
    func enterBackground() {
        EventLog.shared.add("Lyrics in sottofondo (iPhone bloccato o altra app)")
        isInBackground = true
        guard showLiveActivity, auth.isAuthorized else {
            stop()
            return
        }
        start()
        keepAlive.start()
        if !keepAlive.isRunning { stop() }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        lineTask?.cancel()
        lineTask = nil
        keepAlive.stop()
        applyIdleTimer()
        // In background iOS sospende l'app: lo diciamo nella Live Activity invece di lasciarla ferma.
        if showLiveActivity, let track = currentTrack {
            liveActivity.show(.init(
                title: track.title,
                artist: track.artistLine,
                currentLine: "Apri Lyrics per seguire il testo",
                nextLine: "",
                isPlaying: false,
                hasLyrics: false
            ))
        }
    }

    func reset() {
        stop()
        liveActivity.end()
        widgetPublisher.publish(nil)
        lyricsTask?.cancel()
        queueTask?.cancel()
        upcoming = []
        currentTrackID = nil
        playback = .loading
        lyricsState = .idle
        bannerMessage = nil
    }

    func refreshNow() {
        Task { _ = await pollOnce() }
    }

    func retryLyrics() {
        guard let track = currentTrack else { return }
        loadLyrics(for: track, bypassCache: true)
    }

    func networkRestored() {
        bannerMessage = nil
        if case .failed = lyricsState { retryLyrics() }
        refreshNow()
    }

    // MARK: - Live Activity

    /// Aggiorna la Live Activity esattamente quando inizia la riga successiva.
    private func lineLoop() async {
        while !Task.isCancelled {
            let now = Date()
            publishWidget(now: now)
            let delay = refreshLiveActivity(now: now)
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0.1) * 1_000_000_000))
        }
    }

    private func refreshLiveActivity(now: Date) -> TimeInterval {
        guard showLiveActivity else { return 1 }
        guard let snapshot, let track = snapshot.track else {
            // Non la chiudiamo: da sottofondo iOS non ci lascerebbe riaprirla quando riparte la musica.
            // Se la musica non riparte, ci pensa il limite di 10 minuti (vedi pollOnce).
            if playback == .nothingPlaying || isInBackground {
                liveActivity.show(Self.waitingState(blockedUntil: blockedUntil, now: now), inBackground: isInBackground)
            }
            return 1
        }
        // Limite di richieste raggiunto e canzone finita: meglio dirlo che restare fermi sull'ultima riga.
        if blockedUntil > now, snapshot.isPlaying, snapshot.estimatedProgress(at: now) >= track.duration {
            liveActivity.show(Self.waitingState(blockedUntil: blockedUntil, now: now), inBackground: isInBackground)
            return 1
        }
        let result = Self.liveActivityState(
            snapshot: snapshot,
            lyricsState: lyricsState,
            position: playbackPosition(at: now) + liveActivityLead,
            now: now,
            minHold: isInBackground ? lockedUpdateInterval : 0
        )
        if let state = result.state,
           let retry = liveActivity.show(state, inBackground: isInBackground) {
            return min(result.nextChange, retry + 0.05)
        }
        return result.nextChange
    }

    /// Cosa mostrare quando non c'è una canzone da seguire.
    nonisolated static func waitingState(blockedUntil: Date, now: Date) -> LyricsActivityAttributes.ContentState {
        let blocked = blockedUntil > now
        let time = blockedUntil.formatted(date: .omitted, time: .shortened)
        return .init(
            title: "Lyrics",
            artist: "Spotify",
            currentLine: blocked ? "Limite di Spotify: riprendo alle \(time)" : "In attesa della musica…",
            nextLine: "",
            isPlaying: false,
            hasLyrics: false
        )
    }

    private func publishWidget(now: Date) {
        // Esperimento: le ricariche del widget fatte in sottofondo potrebbero "rubare" a iOS gli aggiornamenti
        // della Live Activity (le disegna la stessa estensione). Se disattivate, il widget si aggiorna solo ad
        // app aperta e per il resto segue da solo la sua scaletta.
        if isInBackground, !widgetUpdatesInBackground { return }
        widgetPublisher.publish(inBackground: isInBackground, Self.widgetSnapshot(
            snapshot: snapshot,
            lyricsState: lyricsState,
            position: playbackPosition(at: now) + liveActivityLead,
            now: now,
            upcoming: upcoming
        ))
    }

    /// Legge la coda di Spotify e scarica in anticipo i testi delle prossime canzoni.
    private func refreshQueue() {
        queueTask?.cancel()
        guard Date() >= max(blockedUntil, queueBlockedUntil) else { return }
        lastQueueRefresh = Date()
        let api = api
        let service = lyricsService
        let trackID = currentTrackID
        queueTask = Task { [weak self] in
            let tracks: [Track]
            do {
                tracks = try await api.upcomingTracks(limit: 3)
            } catch SpotifyAPIError.rateLimited(let retryAfter, let quota) {
                self?.queueBlockedUntil = Date().addingTimeInterval(max(retryAfter, 60))
                EventLog.shared.add(Self.limitMessage("la coda", retryAfter: retryAfter, quota: quota))
                return
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.currentTrackID == trackID else { return }
            let known = Dictionary(self.upcoming.map { ($0.track.id, $0.lyrics) }, uniquingKeysWith: { first, _ in first })
            self.upcoming = tracks.map { UpcomingSong(track: $0, lyrics: known[$0.id] ?? nil) }
            for (index, song) in self.upcoming.enumerated() where song.lyrics == nil {
                let result = (try? await service.lyrics(for: song.track, bypassCache: false)) ?? .notFound
                guard !Task.isCancelled, self.currentTrackID == trackID,
                      self.upcoming.indices.contains(index), self.upcoming[index].track.id == song.track.id
                else { return }
                self.upcoming[index].lyrics = result
            }
        }
    }

    /// Dati per il widget: righe con l'orario (sull'orologio dell'iPhone) in cui iniziano.
    nonisolated static func widgetSnapshot(
        snapshot: PlaybackSnapshot?,
        lyricsState: LyricsState,
        position: TimeInterval,
        now: Date,
        upcoming: [UpcomingSong] = []
    ) -> LyricsWidgetSnapshot? {
        guard var widget = currentSongWidgetSnapshot(
            snapshot: snapshot, lyricsState: lyricsState, position: position, now: now
        ) else { return nil }
        guard widget.isPlaying, !upcoming.isEmpty, let songEnd = widget.songEnd else { return widget }

        // Il widget va avanti da solo anche quando la canzone attuale non ha testo sincronizzato.
        if let status = widget.statusLine {
            widget.lines = [.init(start: now.addingTimeInterval(-position), text: status)]
            widget.statusLine = nil
        }
        // Accodiamo le prossime canzoni, ciascuna all'orario in cui inizierà: quando una finisce,
        // il widget passa da solo alla successiva, senza bisogno che Lyrics lo aggiorni.
        var cursor = songEnd
        for song in upcoming {
            guard let result = song.lyrics else { break } // testo non ancora scaricato: ci fermiamo qui
            let start = cursor
            let title = song.track.title
            let artist = song.track.artistLine
            widget.lines.append(.init(start: start, text: "", title: title, artist: artist))
            switch result {
            case .lyrics(let lyrics) where lyrics.isSynced:
                widget.lines += lyrics.lines.compactMap { line in
                    guard let time = line.time, time > 0 else { return nil }
                    return .init(start: start.addingTimeInterval(time), text: line.text, title: title, artist: artist)
                }
            case .lyrics:
                widget.lines.append(.init(start: start.addingTimeInterval(0.01), text: "Testo non sincronizzato", title: title, artist: artist))
            case .instrumental:
                widget.lines.append(.init(start: start.addingTimeInterval(0.01), text: "♪ Brano strumentale", title: title, artist: artist))
            case .notFound:
                widget.lines.append(.init(start: start.addingTimeInterval(0.01), text: "Testo non disponibile", title: title, artist: artist))
            }
            cursor = start.addingTimeInterval(song.track.duration)
        }
        widget.songEnd = cursor
        return widget
    }

    /// Canzone successiva nella coda di Spotify, con il suo testo (nil = non ancora scaricato).
    struct UpcomingSong: Equatable {
        let track: Track
        var lyrics: LyricsResult?
    }

    private nonisolated static func currentSongWidgetSnapshot(
        snapshot: PlaybackSnapshot?,
        lyricsState: LyricsState,
        position: TimeInterval,
        now: Date
    ) -> LyricsWidgetSnapshot? {
        guard let snapshot, let track = snapshot.track else { return nil }
        let playStart = now.addingTimeInterval(-position)
        var widget = LyricsWidgetSnapshot(
            trackID: track.id,
            title: track.title,
            artist: track.artistLine,
            isPlaying: snapshot.isPlaying,
            statusLine: nil,
            lines: [],
            songEnd: snapshot.isPlaying ? playStart.addingTimeInterval(max(track.duration, position + 1)) : nil
        )
        switch lyricsState {
        case .loaded(let lyrics) where lyrics.isSynced:
            if snapshot.isPlaying {
                widget.lines = lyrics.lines.compactMap { line in
                    line.time.map { .init(start: playStart.addingTimeInterval($0), text: line.text) }
                }
            } else {
                let index = lyrics.lineIndex(at: position)
                let text = index.map { lyrics.lines[$0].text } ?? ""
                widget.statusLine = text.isEmpty ? "In pausa" : text
            }
        case .loaded(let lyrics):
            widget.statusLine = lyrics.lines.first { !$0.text.isEmpty }?.text ?? "♪"
        case .idle, .loading:
            widget.statusLine = "Cerco il testo…"
        case .instrumental:
            widget.statusLine = "♪ Brano strumentale"
        case .notFound:
            widget.statusLine = "Testo non disponibile"
        case .failed:
            widget.statusLine = "Testo non caricato"
        }
        return widget
    }

    /// Calcola cosa mostrare e fra quanti secondi cambierà (funzione pura, testabile).
    nonisolated static func liveActivityState(
        snapshot: PlaybackSnapshot,
        lyricsState: LyricsState,
        position: TimeInterval,
        now: Date = Date(),
        minHold: TimeInterval = 0
    ) -> (state: LyricsActivityAttributes.ContentState?, nextChange: TimeInterval) {
        guard let track = snapshot.track else { return (nil, 1) }

        var current = ""
        var next = ""
        var previous = ""
        var afterNext = ""
        var lineIndex = -1
        var lineStart: Date?
        var lineEnd: Date?
        var hasLyrics = false
        var nextChange: TimeInterval = 1

        // Istante (sull'orologio dell'iPhone) in cui il brano è partito: serve alle barre che si muovono da sole.
        let playStart = now.addingTimeInterval(-position)
        let songStart: Date? = snapshot.isPlaying ? playStart : nil
        let songEnd: Date? = snapshot.isPlaying ? playStart.addingTimeInterval(max(track.duration, position + 1)) : nil

        switch lyricsState {
        case .loaded(let lyrics) where lyrics.isSynced:
            hasLyrics = true
            let lines = lyrics.lines
            // A iPhone bloccato le righe troppo ravvicinate vengono mostrate a coppie: un solo aggiornamento
            // invece di due, così nessuna riga viene saltata per il limite di iOS.
            let group = lyrics.lineIndex(at: position).map { Self.lineGroup(containing: $0, in: lines, minHold: minHold) }
            let index = group?.lowerBound
            let following = (group?.upperBound ?? -1) + 1
            lineIndex = index ?? -1
            current = group.map { lines[$0].map(\.text).joined(separator: "\n") } ?? "♪"
            if let index, index > 0 { previous = lines[index - 1].text }
            if lines.indices.contains(following + 1) { afterNext = lines[following + 1].text }
            if lines.indices.contains(following) {
                next = lines[following].text
                if snapshot.isPlaying, let start = lines[following].time {
                    nextChange = min(1, max(0.05, start - position + 0.02))
                }
            }
            if snapshot.isPlaying {
                let start = index.flatMap { lines[$0].time } ?? 0
                let end = lines.indices.contains(following) ? lines[following].time : nil
                lineStart = playStart.addingTimeInterval(start)
                lineEnd = end.map { playStart.addingTimeInterval($0) } ?? songEnd
                if let s = lineStart, let e = lineEnd, e <= s { lineStart = nil; lineEnd = nil }
            }
        case .loaded(let lyrics):
            hasLyrics = true
            current = lyrics.lines.first { !$0.text.isEmpty }?.text ?? "♪"
            next = "Testo non sincronizzato: aprilo sull'iPhone"
        case .idle, .loading:
            current = "Cerco il testo…"
        case .instrumental:
            current = "♪ Brano strumentale"
        case .notFound:
            current = "Testo non disponibile"
        case .failed:
            current = "Testo non caricato"
        }

        let state = LyricsActivityAttributes.ContentState(
            title: track.title,
            artist: track.artistLine,
            currentLine: current.isEmpty ? "♪" : current,
            nextLine: next,
            isPlaying: snapshot.isPlaying,
            hasLyrics: hasLyrics,
            previousLine: previous,
            afterNextLine: afterNext,
            lineIndex: lineIndex,
            lineStart: lineStart,
            lineEnd: lineEnd,
            songStart: songStart,
            songEnd: songEnd
        )
        return (state, nextChange)
    }

    /// Riga da mostrare insieme a quella successiva, se questa arriva prima di `minHold` secondi e sono
    /// entrambe corte. Le coppie si formano sempre partendo dall'inizio della canzone, quindi la stessa
    /// riga finisce sempre nella stessa coppia (anche dopo un salto avanti o indietro).
    nonisolated static func lineGroup(
        containing index: Int, in lines: [LyricLine], minHold: TimeInterval, maxLength: Int = 34
    ) -> ClosedRange<Int> {
        guard minHold > 0 else { return index...index }
        func fits(_ line: LyricLine) -> Bool { !line.text.isEmpty && line.text.count <= maxLength }
        var first = 0
        while first <= index {
            var last = first
            if lines.indices.contains(first + 1), fits(lines[first]), fits(lines[first + 1]),
               let a = lines[first].time, let b = lines[first + 1].time, b - a < minHold {
                last = first + 1
            }
            if index <= last { return first...last }
            first = last + 1
        }
        return index...index
    }

    nonisolated static func limitMessage(_ what: String, retryAfter: TimeInterval, quota: Bool) -> String {
        "Spotify limita le richieste per \(what) (\(quota ? "quota finita" : "troppo ravvicinate")): attesa di \(Int(retryAfter.rounded(.up))) s"
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            let delay = await pollOnce()
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0.5) * 1_000_000_000))
        }
    }

    /// Esegue una lettura e restituisce dopo quanti secondi ripetere.
    private func pollOnce() async -> TimeInterval {
        let wait = blockedUntil.timeIntervalSinceNow
        if wait > 0 { return wait }
        do {
            if isInBackground { keepAlive.ensureRunning() }
            let received = try await api.currentlyPlaying()
            consecutiveErrors = 0
            bannerMessage = nil
            let now = Date()
            // Se tra un controllo e l'altro passa molto più del previsto, iOS ha sospeso Lyrics.
            if isInBackground, let last = lastSuccessfulPoll, now.timeIntervalSince(last) > 20 {
                EventLog.shared.add(String(format: "Lyrics ferma per %.0f s (sospesa da iOS?)", now.timeIntervalSince(last)))
            }
            lastSuccessfulPoll = now
            if isInBackground { lastBackgroundPoll = now }
            // Risposta lenta (rete debole o app sospesa durante l'attesa): la posizione è poco affidabile.
            let slow = (received?.roundTrip ?? 0) > Self.slowResponse
            if slow, let received {
                EventLog.shared.add(String(format: "Risposta di Spotify lenta (%.1f s)", received.roundTrip))
            }
            let snapshot = received.map { Self.reconcile(new: $0, old: self.snapshot, now: now) }

            guard let snapshot, let track = snapshot.track else {
                playback = .nothingPlaying
                return idleDelay(now: now)
            }
            playback = .playing(snapshot)
            if track.id != currentTrackID {
                currentTrackID = track.id
                loadLyrics(for: track, bypassCache: false)
                refreshQueue()
            } else if Date().timeIntervalSince(lastQueueRefresh) > Self.queueRefreshInterval {
                // Canzoni aggiunte o tolte dalla coda: la ricontrolliamo ogni 30 secondi.
                refreshQueue()
            }
            guard snapshot.isPlaying else { return idleDelay(now: now) }
            idleSince = nil
            // Dopo una risposta lenta ricontrolliamo subito per correggere la posizione.
            return slow ? 1 : Self.nextPollDelay(for: snapshot, now: Date(), inBackground: isInBackground)
        } catch let error as SpotifyAuthError {
            if error == .sessionExpired || error == .notSignedIn {
                reset()
                auth.signOut()
                return 60
            }
            return registerFailure(error)
        } catch SpotifyAPIError.rateLimited(let retryAfter, let quota) {
            let pause = max(retryAfter, 5)
            blockedUntil = Date().addingTimeInterval(pause)
            bannerMessage = SpotifyAPIError.rateLimited(retryAfter: pause, quota: quota).errorDescription
            EventLog.shared.add(Self.limitMessage("la canzone", retryAfter: pause, quota: quota))
            return pause
        } catch is CancellationError {
            return 1
        } catch {
            return registerFailure(error)
        }
    }

    /// Musica ferma (assente o in pausa): controlliamo più di rado e, in sottofondo, dopo 10 minuti
    /// ci fermiamo del tutto per non consumare batteria e richieste a Spotify.
    private func idleDelay(now: Date) -> TimeInterval {
        let since = idleSince ?? now
        idleSince = since
        let idle = now.timeIntervalSince(since)
        if isInBackground, idle > Self.idleLimit {
            EventLog.shared.add("Nessuna musica da 10 minuti: Lyrics si ferma")
            stop()
            liveActivity.end()
        }
        return idle < 60 ? 5 : 10
    }

    /// Oltre questo tempo di risposta (secondi) la posizione ricevuta da Spotify è considerata poco affidabile.
    nonisolated static let slowResponse: TimeInterval = 2

    /// Con una risposta lenta, se la canzone e lo stato sono gli stessi e la posizione stimata finora
    /// è coerente (differenza sotto i 4 s), teniamo la stima precedente: altrimenti il testo resterebbe
    /// indietro di metà del tempo di attesa. Un salto vero (avanti/indietro nel brano) viene comunque accettato.
    nonisolated static func reconcile(new: PlaybackSnapshot, old: PlaybackSnapshot?, now: Date) -> PlaybackSnapshot {
        guard new.roundTrip > slowResponse, let old, new.isPlaying, old.isPlaying,
              let id = new.track?.id, old.track?.id == id else { return new }
        let difference = abs(new.estimatedProgress(at: now) - old.estimatedProgress(at: now))
        return difference < 4 ? old : new
    }

    private func registerFailure(_ error: Error) -> TimeInterval {
        if (error as? URLError)?.code == .cancelled { return 1 }
        consecutiveErrors += 1
        bannerMessage = ErrorMessages.userFacing(error)
        if consecutiveErrors == 1 {
            EventLog.shared.add("Spotify non raggiungibile: \(ErrorMessages.userFacing(error))")
        }
        // Backoff esponenziale: 3, 6, 12, 24, 30 secondi.
        return min(30, 3 * pow(2, Double(min(consecutiveErrors - 1, 4))))
    }

    /// Più frequente vicino alla fine del brano, così il testo cambia subito col pezzo successivo.
    /// In sottofondo un controllo ogni 5 secondi invece di 4: meno richieste a Spotify.
    nonisolated static func nextPollDelay(for snapshot: PlaybackSnapshot, now: Date, inBackground: Bool = false) -> TimeInterval {
        guard snapshot.isPlaying, let track = snapshot.track else { return 5 }
        let remaining = track.duration - snapshot.estimatedProgress(at: now)
        return min(inBackground ? 5 : 4, max(1, remaining + 0.8))
    }

    // MARK: - Testi

    private func loadLyrics(for track: Track, bypassCache: Bool) {
        lyricsTask?.cancel()
        lyricsState = .loading
        let service = lyricsService
        lyricsTask = Task { [weak self] in
            do {
                let result = try await service.lyrics(for: track, bypassCache: bypassCache)
                guard let self, !Task.isCancelled, self.currentTrackID == track.id else { return }
                switch result {
                case .lyrics(let lyrics): self.lyricsState = .loaded(lyrics)
                case .instrumental: self.lyricsState = .instrumental
                case .notFound: self.lyricsState = .notFound
                }
            } catch {
                guard let self, !Task.isCancelled, self.currentTrackID == track.id else { return }
                self.lyricsState = .failed(ErrorMessages.userFacing(error))
            }
        }
    }

    // MARK: - Modalità auto

    /// Modalità auto aperta: lo schermo resta sempre acceso e Lyrics resta in primo piano,
    /// così iOS applica subito gli aggiornamenti di Live Activity (CarPlay) e widget.
    private(set) var isCarModeActive = false

    func setCarMode(_ active: Bool) {
        isCarModeActive = active
        widgetPublisher.invalidate()
        applyIdleTimer()
    }

    // MARK: - Schermo

    private func applyIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = (keepScreenOn || isCarModeActive) && pollTask != nil
    }
}
