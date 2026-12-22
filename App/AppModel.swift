import Foundation

/// Oggetti unici dell'app. Stanno qui (e non dentro la finestra) perché il comando "Avvia testo"
/// di Comandi Rapidi può far partire Lyrics in sottofondo, senza che la finestra venga mai aperta.
@MainActor
final class AppModel {
    static let shared = AppModel()

    let auth: SpotifyAuthService
    let nowPlaying: NowPlayingViewModel

    private init() {
        // Se compare senza che tu abbia aperto l'app, iOS l'aveva chiusa e poi rilanciata.
        EventLog.shared.add("Lyrics avviata da zero")
        auth = SpotifyAuthService()
        nowPlaying = NowPlayingViewModel(auth: auth)
    }
}
