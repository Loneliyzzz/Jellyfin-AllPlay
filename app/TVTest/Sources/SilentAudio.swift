import AVFoundation

/// Plays silence, which is what lets iOS keep the app running while the phone is locked.
@MainActor
final class SilentAudio {
    private var player: AVAudioPlayer?
    private var observer: NSObjectProtocol?

    /// - Parameter note: Told about calls and other apps that interrupt it.
    func start(note: @escaping @MainActor (String) -> Void) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback)
        try session.setActive(true)
        let player = try AVAudioPlayer(data: Self.silence)
        player.numberOfLoops = -1
        if !player.play() { note("audio didn't start") }
        self.player = player
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let began = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            MainActor.assumeIsolated {
                note(began ? "audio interrupted" : "audio interruption ended")
                if !began {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self?.player?.play()
                }
            }
        }
    }

    func stop() {
        player?.stop()
        player = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// One second of silence as a WAV file: 8000 samples a second, 16 bits, one channel.
    private static let silence: Data = {
        func bytes<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
        let size: UInt32 = 16000
        var wav = Data("RIFF".utf8) + bytes(36 + size) + Data("WAVEfmt ".utf8)
        wav += bytes(UInt32(16)) + bytes(UInt16(1)) + bytes(UInt16(1))
        wav += bytes(UInt32(8000)) + bytes(UInt32(16000)) + bytes(UInt16(2)) + bytes(UInt16(16))
        wav += Data("data".utf8) + bytes(size) + Data(count: Int(size))
        return wav
    }()
}
