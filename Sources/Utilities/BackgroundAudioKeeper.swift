import AVFoundation
import Foundation

/// Keeps the process running in the background (`UIBackgroundModes: audio`) by looping an inaudible clip in a
/// mixable session, so the live socket keeps streaming while the app is hidden. It never ducks or interrupts
/// other audio and shows no Now Playing controls.
@MainActor
final class BackgroundAudioKeeper {
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private(set) var isRunning = false

    func start() -> Bool {
        guard !isRunning else { return true }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.silentClip)
            player.numberOfLoops = -1
            player.volume = 0
            guard player.play() else {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                return false
            }
            self.player = player
        } catch {
            return false
        }
        isRunning = true
        observe()
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// A phone call or another app's exclusive audio pauses the loop; pick it back up when that ends.
    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap(AVAudioSession.InterruptionType.init) == .ended else { return }
            Task { @MainActor in self?.resume() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.stop()
                _ = self.start()
            }
        })
    }

    private func resume() {
        guard isRunning else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        if player?.isPlaying != true { player?.play() }
    }

    /// One second of 8 kHz 16-bit mono silence as a WAV file.
    static let silentClip: Data = {
        let sampleRate: UInt32 = 8000
        let samples = Data(count: Int(sampleRate) * 2)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + samples.count))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(sampleRate)
        append(sampleRate * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(samples.count))
        data.append(samples)
        return data
    }()
}
