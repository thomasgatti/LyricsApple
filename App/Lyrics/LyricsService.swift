import Foundation

/// Testi già trovati (o scelti a mano), salvati sull'iPhone: utili in galleria o con poco segnale.
/// Stanno in Application Support e non in Caches, che iOS può svuotare quando lo spazio scarseggia.
struct LyricsCache {
    private let directory: URL

    init(directory: URL? = nil, fileManager: FileManager = .default) {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var url = directory ?? support.appendingPathComponent("lyrics", isDirectory: true)
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        // Si possono sempre riscaricare: inutile occupare spazio nel backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        self.directory = url
    }

    private func fileURL(for trackID: String) -> URL {
        let safe = trackID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? String(trackID.hashValue)
        return directory.appendingPathComponent(safe).appendingPathExtension("json")
    }

    func load(trackID: String) -> LyricsResult? {
        guard let data = try? Data(contentsOf: fileURL(for: trackID)) else { return nil }
        return try? JSONDecoder().decode(LyricsResult.self, from: data)
    }

    func save(_ result: LyricsResult, trackID: String) {
        guard let data = try? JSONEncoder().encode(result) else { return }
        try? data.write(to: fileURL(for: trackID), options: .atomic)
    }
}

/// Unisce fonte dei testi e cache.
struct LyricsService {
    let provider: any LyricsProvider
    let cache: LyricsCache

    var sourceName: String { provider.name }

    func alternatives(for track: Track) async throws -> [LyricsAlternative] {
        try await provider.alternatives(for: LyricsQuery(track: track))
    }

    func lyrics(for track: Track, bypassCache: Bool) async throws -> LyricsResult {
        let cached = cache.load(trackID: track.id)
        // Un testo senza tempi lo ricontrolliamo: nel frattempo potrebbe esserci quello sincronizzato.
        if !bypassCache, let cached, cached.isSynced || cached == .instrumental {
            return cached
        }
        let result: LyricsResult
        do {
            result = try await provider.fetchLyrics(for: LyricsQuery(track: track))
        } catch {
            guard let cached else { throw error }
            return cached
        }
        if result == .notFound, let cached { return cached }
        // "Non trovato" non viene salvato: il database cresce e il brano potrebbe arrivare in seguito.
        if result != .notFound {
            cache.save(result, trackID: track.id)
        }
        return result
    }
}
