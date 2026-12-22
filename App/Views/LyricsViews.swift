import SwiftUI

/// Sceglie cosa mostrare in base allo stato dei testi.
struct LyricsContainer: View {
    @Environment(NowPlayingViewModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            switch model.lyricsState {
            case .idle, .loading:
                ProgressView("Cerco il testo…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let lyrics):
                if lyrics.isSynced {
                    SyncedLyricsView(lyrics: lyrics)
                } else {
                    PlainLyricsView(lyrics: lyrics)
                }
            case .instrumental:
                MessageView(title: "Brano strumentale", subtitle: "Goditi la musica.", systemImage: "pianokeys")
            case .notFound:
                MessageView(
                    title: "Testo non disponibile",
                    subtitle: "Non ho trovato il testo di questo brano.",
                    systemImage: "text.badge.xmark",
                    actionTitle: "Riprova",
                    action: model.retryLyrics
                )
                ChangeVersionButton()
            case .failed(let message):
                MessageView(
                    title: "Impossibile caricare il testo",
                    subtitle: message,
                    systemImage: "exclamationmark.triangle",
                    actionTitle: "Riprova",
                    action: model.retryLyrics
                )
            }

            if case .loaded(let lyrics) = model.lyricsState {
                if lyrics.isSynced {
                    SyncNudgeBar()
                }
                Text(lyrics.isSynced ? "Testo sincronizzato · \(lyrics.source)" : "Testo non sincronizzato · \(lyrics.source)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ChangeVersionButton()
            }
        }
    }
}

/// Tasti rapidi per correggere al volo un testo in ritardo o in anticipo.
struct SyncNudgeBar: View {
    @Environment(NowPlayingViewModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Button { model.nudgeSyncOffset(by: -0.5) } label: {
                Label("Ritarda", systemImage: "minus")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 36)
            }
            .accessibilityLabel("Testo più tardi di mezzo secondo")

            Button {
                if model.currentTrack != nil { model.resetSongOffset() } else { model.syncOffset = 0 }
            } label: {
                VStack(spacing: 0) {
                    Text(String(format: "%+.2f s", model.currentTrack != nil ? model.songOffset : model.syncOffset))
                        .font(.caption.monospacedDigit())
                    if model.currentTrack != nil {
                        Text("questa canzone")
                            .font(.system(size: 9))
                            .opacity(0.6)
                    }
                }
                .frame(minWidth: 72)
            }
            .accessibilityLabel("Correzione del testo per questa canzone, tocca per azzerare")

            Button { model.nudgeSyncOffset(by: 0.5) } label: {
                Label("Anticipa", systemImage: "plus")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 36)
            }
            .accessibilityLabel("Testo prima di mezzo secondo")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(.white)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

/// Dimensione del testo nell'app, scelta in Impostazioni → Schermo.
enum LyricsTextSize {
    static let key = "lyricsTextScale"
    static let range = 0.8...1.6
}

/// Testo sincronizzato: la riga corrente è evidenziata e centrata automaticamente.
struct SyncedLyricsView: View {
    @Environment(NowPlayingViewModel.self) private var model
    let lyrics: Lyrics

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { context in
            // `equatable`: cinque volte al secondo controlliamo la riga, ma ridisegniamo solo quando cambia.
            LyricsScroll(lines: lyrics.lines, currentIndex: model.currentLineIndex(at: context.date))
                .equatable()
        }
    }
}

private struct LyricsScroll: View, Equatable {
    let lines: [LyricLine]
    let currentIndex: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentIndex == rhs.currentIndex && lhs.lines == rhs.lines
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    Color.clear.frame(height: 80)
                    ForEach(lines) { line in
                        LyricLineView(text: line.text, state: state(for: line.id))
                            .id(line.id)
                    }
                    Color.clear.frame(height: 320)
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                if let currentIndex { proxy.scrollTo(currentIndex, anchor: Self.anchor) }
            }
            .onChange(of: currentIndex) { _, newIndex in
                guard let newIndex else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.45)) {
                    proxy.scrollTo(newIndex, anchor: Self.anchor)
                }
            }
        }
    }

    private static let anchor = UnitPoint(x: 0.5, y: 0.35)

    private func state(for index: Int) -> LyricLineView.LineState {
        guard let currentIndex else { return .upcoming }
        if index == currentIndex { return .current }
        return index < currentIndex ? .past : .upcoming
    }
}

private struct LyricLineView: View {
    enum LineState { case past, current, upcoming }

    let text: String
    let state: LineState
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(LyricsTextSize.key) private var textScale = 1.0
    /// Segue anche la dimensione del testo scelta nelle Impostazioni dell'iPhone.
    @ScaledMetric(relativeTo: .title) private var baseSize: CGFloat = 28

    var body: some View {
        Text(text.isEmpty ? "♪" : text)
            .font(.system(size: baseSize * textScale, weight: .bold, design: .rounded))
            .foregroundStyle(color)
            .scaleEffect(state == .current ? 1.0 : 0.96, anchor: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: state)
            .accessibilityAddTraits(state == .current ? .isSelected : [])
    }

    private var color: Color {
        switch state {
        case .current: return .white
        case .past: return .white.opacity(contrast == .increased ? 0.65 : 0.35)
        case .upcoming: return .white.opacity(contrast == .increased ? 0.8 : 0.55)
        }
    }
}

/// Testo senza tempi: semplice scorrimento manuale.
struct PlainLyricsView: View {
    let lyrics: Lyrics
    @AppStorage(LyricsTextSize.key) private var textScale = 1.0
    @ScaledMetric(relativeTo: .title2) private var baseSize: CGFloat = 22

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(lyrics.lines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .font(.system(size: baseSize * textScale, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
