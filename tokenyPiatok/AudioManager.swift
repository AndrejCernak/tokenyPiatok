import AVFoundation

final class AudioManager {
    static let shared = AudioManager()
    private var player: AVQueuePlayer?

    /// ✅ Info o tom, či práve prehráva zvuk
    var isPlaying: Bool {
        return player?.timeControlStatus == .playing
    }

    // MARK: - Play ringtone
    func playRingtone() {
        // Ak už hrá, nerob nič
        if player != nil {
            print("⚠️ [AudioManager] Ringtone already playing — skipping new playback")
            return
        }

        stopRingtone()
        print("🎵 [AudioManager] playRingtone() called")

        guard let url = Bundle.main.url(forResource: "ringtone", withExtension: "wav") else {
            print("❌ [AudioManager] ringtone.wav not found in bundle")
            return
        }

        let session = AVAudioSession.sharedInstance()

        // 🔄 Najprv krátko deaktivuj, aby si uvoľnil CallKit / iné session
        do {
            print("🧹 [AudioManager] Deactivating existing AVAudioSession (notifyOthersOnDeactivation)")
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            print("⚠️ [AudioManager] Couldn't deactivate previous AVAudioSession: \(error.localizedDescription)")
        }

        // 🕒 Delay na vyriešenie race condition s CallKit
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }

            do {
                print("🎚️ [AudioManager] Setting AVAudioSession category: .playback + .mixWithOthers")
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])

                print("✅ [AudioManager] Activating AVAudioSession (playback mode)")
                try session.setActive(true)

                let item = AVPlayerItem(url: url)
                self.player = AVQueuePlayer(items: [item])
                self.player?.actionAtItemEnd = .none

                // 🔁 Loopovanie
                NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    print("🔁 [AudioManager] Ringtone looped (restarting)")
                    self?.player?.seek(to: .zero)
                    self?.player?.play()
                }

                self.player?.play()
                print("🎶 [AudioManager] Ringtone started successfully")

            } catch {
                print("❌ [AudioManager] playRingtone() error: \(error.localizedDescription)")
            }
        }
    }


    // MARK: - Stop ringtone
    func stopRingtone() {
        if player != nil {
            print("🔇 [AudioManager] Stopping ringtone playback")
        }
        player?.pause()
        player?.removeAllItems()
        player = nil
    }

    // MARK: - Reset Audio Session
    func resetAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            print("🔄 [AudioManager] Resetting AVAudioSession to inactive")
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            print("✅ [AudioManager] AVAudioSession successfully reset")
        } catch {
            print("❌ [AudioManager] resetAudioSession() error: \(error.localizedDescription)")
        }
    }

    // MARK: - Debug Helper
    func printCurrentAudioState() {
        let s = AVAudioSession.sharedInstance()
        print("""
        🔍 [AudioManager] Manual print
        ├─ Category: \(s.category)
        ├─ Mode: \(s.mode)
        ├─ Active: \(s.isOtherAudioPlaying ? "❌ (other audio playing)" : "✅ active")
        ├─ Inputs: \(s.currentRoute.inputs.map(\.portType.rawValue))
        └─ Outputs: \(s.currentRoute.outputs.map(\.portType.rawValue))
        """)
    }
}

