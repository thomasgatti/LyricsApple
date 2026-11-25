import Foundation

/// Piccolo registro degli imprevisti (audio interrotto, Lyrics sospesa da iOS, rete lenta...),
/// visibile in Impostazioni → Diagnostica. Serve a capire perché il testo si è fermato.
/// Tiene le ultime `limit` righe e le salva, così restano anche se iOS chiude l'app.
@MainActor
@Observable
final class EventLog {
    static let shared = EventLog()
    static let limit = 40
    private static let key = "eventLog"

    private(set) var entries: [String]

    init(defaults: UserDefaults = .standard) {
        entries = defaults.stringArray(forKey: Self.key) ?? []
    }

    func add(_ message: String, at date: Date = Date()) {
        let time = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
        entries.insert("\(time)  \(message)", at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        UserDefaults.standard.set(entries, forKey: Self.key)
    }

    func clear() {
        entries = []
        UserDefaults.standard.removeObject(forKey: Self.key)
    }
}
