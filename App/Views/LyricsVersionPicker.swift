import SwiftUI

/// Tasto sotto il testo: apre l'elenco delle altre versioni disponibili.
struct ChangeVersionButton: View {
    @State private var isPresented = false

    var body: some View {
        Button("Testo sbagliato o fuori tempo? Cambialo") { isPresented = true }
            .font(.caption)
            .foregroundStyle(LyricsPalette.accent)
            .frame(minHeight: 32)
            .sheet(isPresented: $isPresented) { LyricsVersionPicker() }
    }
}

/// Elenco delle versioni del testo della canzone in corso. La scelta viene ricordata.
struct LyricsVersionPicker: View {
    private enum LoadState {
        case loading
        case loaded([LyricsAlternative])
        case failed(String)
    }

    @Environment(NowPlayingViewModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var state: LoadState = .loading
    /// Canzone per cui è stato aperto l'elenco: può cambiare mentre si sceglie.
    @State private var track: Track?

    var body: some View {
        NavigationStack {
            Group {
                switch state {
                case .loading:
                    ProgressView("Cerco le altre versioni…")
                case .failed(let message):
                    MessageView(title: "Ricerca non riuscita", subtitle: message, systemImage: "wifi.exclamationmark",
                                actionTitle: "Riprova") { Task { await load() } }
                case .loaded(let versions) where versions.isEmpty:
                    MessageView(title: "Nessun'altra versione", subtitle: "Per questa canzone non ci sono altri testi.",
                                systemImage: "text.magnifyingglass")
                case .loaded(let versions):
                    list(versions)
                }
            }
            .navigationTitle(track?.title ?? "Versioni del testo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fine") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private func list(_ versions: [LyricsAlternative]) -> some View {
        List {
            Section {
                ForEach(versions) { version in
                    Button {
                        if let track { model.chooseLyrics(version.lyrics, for: track) }
                        dismiss()
                    } label: {
                        row(version)
                    }
                }
            } footer: {
                Text("Scegli quella che parte insieme alla voce. Lyrics se la ricorda e azzera la correzione dei secondi di questa canzone.")
            }
        }
    }

    private func row(_ version: LyricsAlternative) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(version.summary).font(.headline)
                Text(version.lyrics.lines.first { !$0.text.isEmpty }?.text ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(version.votes == 1 ? "1 testo con questi tempi" : "\(version.votes) testi con questi tempi")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if case .loaded(let current) = model.lyricsState, current == version.lyrics {
                Image(systemName: "checkmark").accessibilityLabel("In uso")
            }
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        guard let current = track ?? model.currentTrack else {
            state = .loaded([])
            return
        }
        track = current
        state = .loading
        do {
            state = .loaded(try await model.lyricsAlternatives(for: current))
        } catch {
            state = .failed(ErrorMessages.userFacing(error))
        }
    }
}
