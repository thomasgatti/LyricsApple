import AVFoundation
import Foundation
import UIKit

/// Mantiene Lyrics attiva quando l'iPhone è bloccato o l'app è in background, così Live Activity
/// e widget (schermata di blocco e CarPlay) continuano a seguire il testo.
///
/// Come funziona: riproduce in loop un file di silenzio con una sessione audio "mixWithOthers",
/// che si somma a Spotify senza interromperlo né sostituirlo nei controlli "In riproduzione".
/// Usa `AVAudioPlayer` (più robusto di `AVAudioEngine`, che si ferma da solo quando cambia
/// l'uscita audio, per esempio collegando CarPlay) e si riavvia dopo interruzioni e cambi di uscita.
/// Richiede `UIBackgroundModes = audio` in Info.plist.
/// Nota: è adatto a un'app personale; l'App Store non accetterebbe questo uso dell'audio in background.
@MainActor
final class BackgroundKeepAlive {
    private var player: AVAudioPlayer?
    private var wantsToRun = false
    private var observers: [NSObjectProtocol] = []

    /// Quante volte è stato necessario riavviarlo (per la diagnostica nelle Impostazioni).
    private(set) var restartCount = 0

    var isRunning: Bool { player?.isPlaying == true }

    init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            AVAudioSession.interruptionNotification,
            AVAudioSession.routeChangeNotification,
            AVAudioSession.mediaServicesWereResetNotification,
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let isInterruption = notification.name == AVAudioSession.interruptionNotification
                let isInterruptionBegin = isInterruption
                    && (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                        == AVAudioSession.InterruptionType.began.rawValue
                let rebuild = notification.name == AVAudioSession.mediaServicesWereResetNotification
                let routeReason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                MainActor.assumeIsolated {
                    guard let self, self.wantsToRun else { return }
                    if isInterruptionBegin {
                        if self.interruptedAt == nil {
                            self.interruptedAt = Date()
                            EventLog.shared.add("Audio di sottofondo interrotto (Siri, chiamata, navigatore…)")
                        }
                        self.beginGracePeriod()
                    } else if isInterruption {
                        EventLog.shared.add("Fine interruzione audio: riparto")
                    } else if rebuild {
                        EventLog.shared.add("Servizi audio di iOS riavviati")
                        self.player = nil
                    } else if let routeReason, routeReason == .newDeviceAvailable || routeReason == .oldDeviceUnavailable {
                        EventLog.shared.add(routeReason == .newDeviceAvailable ? "Uscita audio collegata" : "Uscita audio scollegata")
                    }
                    // Fine telefonata/Siri, CarPlay collegato o scollegato, servizi audio riavviati: ripartiamo.
                    // Anche all'INIZIO di un'interruzione riproviamo a breve: spesso iOS non manda la "fine"
                    // e senza audio Lyrics verrebbe sospesa dopo pochi secondi.
                    self.ensureRunning()
                    self.scheduleRetries()
                }
            })
        }
    }

    private var retryTask: Task<Void, Never>?
    /// Inizio dell'interruzione in corso (nil = nessuna).
    private var interruptedAt: Date?
    private var graceTask: UIBackgroundTaskIdentifier = .invalid

    /// Attese tra un tentativo e l'altro: fitte all'inizio, poi più rade, per circa 30 secondi in tutto.
    nonisolated static let retryDelays: [Double] = [0.5, 0.5, 1, 1, 1, 1] + Array(repeating: 2, count: 12)

    private func scheduleRetries() {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            for delay in Self.retryDelays {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                if self.isRunning { self.noteRunning() } else { self.ensureRunning() }
            }
            self?.endGracePeriod()
        }
    }

    /// Senza audio iOS sospenderebbe Lyrics dopo pochi secondi: chiediamo il tempo extra che concede
    /// (di solito una trentina di secondi) per riuscire a far ripartire il silenzio.
    private func beginGracePeriod() {
        guard graceTask == .invalid else { return }
        graceTask = UIApplication.shared.beginBackgroundTask(withName: "Ripresa audio") { [weak self] in
            MainActor.assumeIsolated {
                EventLog.shared.add("Interruzione lunga: iOS può sospendere Lyrics")
                self?.endGracePeriod()
            }
        }
    }

    private func endGracePeriod() {
        guard graceTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(graceTask)
        graceTask = .invalid
    }

    /// L'audio sta andando: chiude l'eventuale interruzione e la annota nel registro.
    private func noteRunning() {
        if let start = interruptedAt {
            EventLog.shared.add(String(format: "Audio di sottofondo ripartito dopo %.0f s", Date().timeIntervalSince(start)))
        } else if lastFailure != nil {
            EventLog.shared.add("Audio di sottofondo ripartito")
        }
        interruptedAt = nil
        lastFailure = nil
        endGracePeriod()
    }

    func start() {
        wantsToRun = true
        ensureRunning()
    }

    /// Da chiamare spesso (a ogni controllo su Spotify): se il silenzio si è fermato, lo fa ripartire.
    func ensureRunning() {
        guard wantsToRun, !isRunning else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if player == nil {
                let player = try AVAudioPlayer(data: Self.silentWAV)
                player.numberOfLoops = -1
                player.prepareToPlay()
                self.player = player
            } else {
                restartCount += 1
            }
            if player?.play() == true {
                noteRunning()
            } else {
                noteFailure("play non riuscito")
            }
        } catch {
            player = nil
            noteFailure(error.localizedDescription)
        }
    }

    private var lastFailure: String?

    private func noteFailure(_ reason: String) {
        // Una sola riga per serie di errori uguali, per non riempire il registro.
        if lastFailure != reason { EventLog.shared.add("Audio di sottofondo NON ripartito: \(reason)") }
        lastFailure = reason
    }

    func stop() {
        wantsToRun = false
        retryTask?.cancel()
        interruptedAt = nil
        endGracePeriod()
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Un secondo di silenzio (WAV PCM 16 bit, mono, 8 kHz) creato in memoria.
    nonisolated static let silentWAV: Data = {
        let sampleRate: UInt32 = 8_000
        let samples = sampleRate // 1 secondo
        let dataSize = samples * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16))
        append(UInt16(1)); append(UInt16(1))            // PCM, mono
        append(sampleRate); append(sampleRate * 2)      // frequenza, byte al secondo
        append(UInt16(2)); append(UInt16(16))           // byte per campione, bit
        data.append(contentsOf: Array("data".utf8)); append(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }()
}
