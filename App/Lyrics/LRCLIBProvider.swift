import Foundation

/// Testi da LRCLIB (https://lrclib.net): database aperto e gratuito, senza chiave API.
/// Documentazione: https://lrclib.net/docs
struct LRCLIBProvider: LyricsProvider {
    let name = "LRCLIB"
    private let session: URLSession
    private let baseURL = URL(string: "https://lrclib.net/api")!

    init(session: URLSession = .shared) {
        self.session = session
    }

    struct Record: Decodable, Equatable {
        let id: Int
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    func fetchLyrics(for query: LyricsQuery) async throws -> LyricsResult {
        let cleanedTitle = TitleCleaner.clean(query.title)
        // 1) Tutte le versioni disponibili: la stessa canzone ne ha spesso una ventina, con tempi diversi.
        //    Prendiamo i tempi su cui concorda la maggioranza (vedi `ranked`).
        var searchError: LyricsError?
        var records: [Record] = []
        do {
            records = try await search(title: cleanedTitle, artist: query.artist)
        } catch let error as LyricsError {
            searchError = error
        }
        let best = Self.ranked(records, for: query).first?.result
        if let best, best.isSynced { return best }

        // 2) Corrispondenza esatta, prima col titolo originale e poi con quello "pulito".
        var exact = try await getExact(title: query.title, artist: query.artist, album: query.album, duration: query.duration)
            .flatMap(Self.result)
        if exact == nil, cleanedTitle != query.title {
            exact = try await getExact(title: cleanedTitle, artist: query.artist, album: nil, duration: query.duration)
                .flatMap(Self.result)
        }
        if let exact, exact.isSynced { return exact }

        // 3) Ricerca libera, per titoli scritti in modo un po' diverso.
        if best == nil, exact == nil {
            let loose = (try? await search(freeText: "\(cleanedTitle) \(query.artist)")) ?? []
            if let result = Self.ranked(loose, for: query).first?.result { return result }
        }
        if let result = best ?? exact { return result }
        if let searchError { throw searchError }
        return .notFound
    }

    func alternatives(for query: LyricsQuery) async throws -> [LyricsAlternative] {
        let title = TitleCleaner.clean(query.title)
        var records = try await search(title: title, artist: query.artist)
        records += (try? await search(freeText: "\(title) \(query.artist)")) ?? []
        return Self.distinctVersions(in: records, for: query)
    }

    // MARK: - Rete

    private func getExact(title: String, artist: String, album: String?, duration: TimeInterval) async throws -> Record? {
        var items = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
        ]
        if let album, !album.isEmpty { items.append(URLQueryItem(name: "album_name", value: album)) }
        if duration >= 1 { items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }

        let (data, status) = try await request(path: "get", items: items)
        if status == 404 { return nil }
        guard status == 200 else { throw LyricsError.server(status: status) }
        return try JSONDecoder().decode(Record.self, from: data)
    }

    private func search(title: String, artist: String) async throws -> [Record] {
        try await search(items: [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
        ])
    }

    private func search(freeText: String) async throws -> [Record] {
        try await search(items: [URLQueryItem(name: "q", value: freeText)])
    }

    private func search(items: [URLQueryItem]) async throws -> [Record] {
        let (data, status) = try await request(path: "search", items: items)
        if status == 404 { return [] }
        guard status == 200 else { throw LyricsError.server(status: status) }
        return try JSONDecoder().decode([Record].self, from: data)
    }

    private func request(path: String, items: [URLQueryItem]) async throws -> (Data, Int) {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.setValue(AppConfig.lyricsUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        if status == 429 { throw LyricsError.rateLimited }
        return (data, status)
    }

    // MARK: - Logica di scelta (testabile)

    static func result(from record: Record) -> LyricsResult? {
        if let synced = record.syncedLyrics, !synced.isEmpty {
            let lines = LRCParser.parse(synced)
            if !lines.isEmpty { return .lyrics(Lyrics(lines: lines, isSynced: true, source: "LRCLIB")) }
        }
        if let plain = record.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .lyrics(.plain(plain, source: "LRCLIB"))
        }
        if record.instrumental == true { return .instrumental }
        return nil
    }

    struct Candidate {
        let record: Record
        let result: LyricsResult
        /// Quante versioni (compresa questa) hanno praticamente gli stessi tempi.
        var votes = 1
        var score = 0.0
    }

    static func bestMatch(in records: [Record], for query: LyricsQuery) -> Record? {
        ranked(records, for: query).first?.record
    }

    /// Candidati accettabili (artista e durata compatibili), dal migliore al peggiore.
    static func ranked(_ records: [Record], for query: LyricsQuery, durationTolerance: Double = 4) -> [Candidate] {
        let wantedArtist = TitleCleaner.normalize(query.artist)
        let wantedTitle = TitleCleaner.key(TitleCleaner.clean(query.title))
        guard !wantedArtist.isEmpty else { return [] }

        func difference(_ record: Record) -> Double {
            guard let duration = record.duration, query.duration > 0 else { return 0 }
            return abs(duration - query.duration)
        }
        var seen = Set<Int>()
        let accepted: [Candidate] = records.compactMap { record in
            let artist = TitleCleaner.normalize(record.artistName ?? "")
            let title = TitleCleaner.key(TitleCleaner.clean(record.trackName ?? ""))
            guard seen.insert(record.id).inserted,
                  !artist.isEmpty, artist.contains(wantedArtist) || wantedArtist.contains(artist),
                  title.isEmpty || wantedTitle.isEmpty || title.contains(wantedTitle) || wantedTitle.contains(title),
                  difference(record) <= durationTolerance,
                  let result = Self.result(from: record) else { return nil }
            return Candidate(record: record, result: result)
        }
        // Votano solo le versioni con la durata giusta: un'altra registrazione ha altri tempi.
        let voters = accepted.filter { difference($0.record) <= 2 }.compactMap { $0.result.timing }

        return accepted.map { candidate in
            var candidate = candidate
            var score = -difference(candidate.record)
            if let timing = candidate.result.timing {
                candidate.votes = max(1, voters.filter { $0.matches(timing) }.count)
                score += 10 + min(5, Double(candidate.votes - 1))
            } else if candidate.result != .instrumental {
                score += 2
            }
            if TitleCleaner.key(candidate.record.trackName ?? "") == wantedTitle { score += 5 }
            candidate.score = score
            return candidate
        }
        .enumerated()
        .sorted { $0.element.score == $1.element.score ? $0.offset < $1.offset : $0.element.score > $1.element.score }
        .map(\.element)
    }

    /// Una sola voce per ogni gruppo di versioni con gli stessi tempi, per la scelta a mano.
    static func distinctVersions(in records: [Record], for query: LyricsQuery) -> [LyricsAlternative] {
        var versions: [LyricsAlternative] = []
        var timings: [LyricsTiming] = []
        for candidate in ranked(records, for: query, durationTolerance: 15) {
            guard case .lyrics(let lyrics) = candidate.result, let timing = candidate.result.timing,
                  !timings.contains(where: { $0.matches(timing) }) else { continue }
            timings.append(timing)
            versions.append(LyricsAlternative(id: candidate.record.id, lyrics: lyrics, votes: candidate.votes, start: timing.start))
        }
        return versions
    }
}

/// Normalizza i titoli Spotify per la ricerca dei testi.
enum TitleCleaner {
    private static let suffixKeywords = [
        "remaster", "live", "version", "edit", "mix", "mono", "stereo",
        "acoustic", "demo", "deluxe", "bonus", "feat", "from ", "recorded", "session",
    ]
    private static let featMarkers = ["(feat.", "(ft.", "(featuring", "(with ", "[feat.", "[ft."]

    static func clean(_ title: String) -> String {
        var result = title
        if let dash = result.range(of: " - ") {
            let suffix = result[dash.upperBound...].lowercased()
            if suffixKeywords.contains(where: { suffix.contains($0) }) {
                result = String(result[..<dash.lowerBound])
            }
        }
        for marker in featMarkers {
            if let range = result.range(of: marker, options: .caseInsensitive) {
                result = String(result[..<range.lowerBound])
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Solo lettere e numeri: apostrofi (’ o '), trattini e spazi scritti in modo diverso non contano.
    static func key(_ text: String) -> String {
        normalize(text).filter { $0.isLetter || $0.isNumber }
    }

    static func normalize(_ text: String) -> String {
        var value = text
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("the ") { value = String(value.dropFirst(4)) }
        return value
    }
}
