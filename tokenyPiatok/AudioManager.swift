import AVFoundation

final class AudioManager {
    static let shared = AudioManager()

    // 🔥 Použijeme AVQueuePlayer + AVPlayerLooper namiesto AVAudioPlayer
    // Lepšie zvláda .voiceChat session config a session activation timing
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var ringbackURL: URL?
    private var shouldBeRinging = false

    var isPlaying: Bool {
        guard let player else { return false }
        return player.timeControlStatus == .playing
    }

    private init() {
        ringbackURL = Bundle.main.url(forResource: "ringtone", withExtension: "wav")

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
    }

    // MARK: - Ringback

    func playRingback() {
        if isPlaying {
            print("⚠️ [AudioManager] Already playing")
            return
        }

        guard let url = ringbackURL else {
            print("❌ [AudioManager] ringtone.wav not found")
            return
        }

        shouldBeRinging = true
        startPlayer(with: url)
    }

    func playRingtone() { playRingback() }

    func stopRingback() {
        shouldBeRinging = false
        if player != nil {
            print("🔇 [AudioManager] Stopping ringback")
        }
        player?.pause()
        player?.removeAllItems()
        player = nil
        looper = nil
    }

    func stopRingtone() { stopRingback() }

    func resetAudioSession() {
        // CallKit owns the session
    }

    // MARK: - Internals

    private func startPlayer(with url: URL) {
        // AVPlayerLooper potrebuje AVQueuePlayer s prvým item-om
        let item = AVPlayerItem(url: url)
        let queue = AVQueuePlayer(playerItem: item)
        queue.volume = 1.0
        queue.actionAtItemEnd = .advance
        queue.automaticallyWaitsToMinimizeStalling = false

        let looper = AVPlayerLooper(player: queue, templateItem: item)
        self.player = queue
        self.looper = looper

        queue.play()

        let route = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? "?"
        print("🎶 [AudioManager] Ringback started via AVQueuePlayer (route=\(route), volume=\(queue.volume))")
    }

    // MARK: - Notifications

    @objc private func handleInterruption(_ notification: Notification) {
        guard
            let userInfo = notification.userInfo,
            let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else { return }

        switch type {
        case .began:
            print("🔇 [AudioManager] Interruption BEGAN")
        case .ended:
            print("🔊 [AudioManager] Interruption ENDED (shouldBeRinging=\(shouldBeRinging))")
            guard shouldBeRinging else { return }
            // Re-spusti ak treba
            if isPlaying == false {
                if let url = ringbackURL {
                    startPlayer(with: url)
                }
            } else {
                player?.play()
            }
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard shouldBeRinging else { return }
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? "?"
        print("🔀 [AudioManager] Route change → \(route), playing=\(isPlaying)")

        // Po route change AVQueuePlayer občas pause-ne — explicitne resume
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.shouldBeRinging else { return }
            if self.isPlaying == false {
                print("🔄 [AudioManager] Re-starting player after route change")
                if let p = self.player {
                    p.play()
                } else if let url = self.ringbackURL {
                    self.startPlayer(with: url)
                }
            }
        }
    }

    @objc private func handleMediaReset(_ notification: Notification) {
        print("⚠️ [AudioManager] Media services reset")
        guard shouldBeRinging, let url = ringbackURL else { return }
        startPlayer(with: url)
    }
}
