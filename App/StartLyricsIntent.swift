import AppIntents
import Foundation

/// Comando "Avvia testo" per Comandi Rapidi: avvia la Live Activity senza aprire l'app.
/// Pensato per l'automazione "Quando CarPlay si collega".
///
/// `LiveActivityIntent` permette di creare la Live Activity dal sottofondo (altrimenti iOS lo vieta),
/// `AudioPlaybackIntent` di avviare l'audio silenzioso che tiene sveglia Lyrics.
struct StartLyricsIntent: LiveActivityIntent, AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Avvia testo"
    static let description = IntentDescription(
        "Mostra il testo della canzone su CarPlay e sulla schermata di blocco, senza aprire Lyrics."
    )
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try await AppModel.shared.nowPlaying.startFromShortcut()
        return .result()
    }
}

/// Fa comparire "Avvia testo" in Comandi Rapidi, sotto Lyrics, senza doverlo configurare.
struct LyricsShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartLyricsIntent(),
            phrases: ["Avvia il testo con \(.applicationName)"],
            shortTitle: "Avvia testo",
            systemImageName: "quote.bubble.fill"
        )
    }
}

/// Motivi per cui il comando non può partire, mostrati da Comandi Rapidi.
enum StartLyricsError: Error, CustomLocalizedStringResourceConvertible {
    case notSignedIn
    case activitiesDisabled
    case audioFailed

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notSignedIn: "Apri Lyrics e collega Spotify."
        case .activitiesDisabled: "Attiva le Attività in tempo reale per Lyrics nelle Impostazioni dell'iPhone."
        case .audioFailed: "iOS non ha permesso a Lyrics di partire in sottofondo. Aprila a mano."
        }
    }
}
