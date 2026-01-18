import Foundation
import WebRTC
import AVFoundation

final class WebRTCManager: NSObject {
    private var factory: RTCPeerConnectionFactory!
    private var peer: RTCPeerConnection!
    private var audioTrack: RTCAudioTrack!
    private var remoteAudioTrack: RTCAudioTrack?
    private let signaling: SignalingClient
    private var pendingRemoteCandidates: [RTCIceCandidate] = []

    var onSpeakerChanged: ((Bool) -> Void)?
    var onMuteChanged: ((Bool) -> Void)?

    // Posledný známy stav mikrofónu
    private var desiredMicEnabled: Bool = true

    // ICE servery
    private let iceServers = [
        RTCIceServer(urlStrings: [
            "stun:stun.l.google.com:19302",
            "stun:stun1.l.google.com:19302"
        ])
    ]

    private var isReactingToSystemMute = false
    // MARK: - Public accessors
    var currentPeer: RTCPeerConnection? {
        return peer
    }


    // MARK: - Init
    init(signaling: SignalingClient) {
        self.signaling = signaling
        super.init()
        RTCInitializeSSL()
        factory = RTCPeerConnectionFactory()
        wireSignalingCallbacks()

        // 🎧 Sleduj zmeny audioroutu
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )

        // 🔇 Sleduj CallKit mute/unmute
        NotificationCenter.default.addObserver(
            forName: .systemMuteChanged,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self else { return }
            guard let muted = notif.userInfo?["muted"] as? Bool else { return }

            print("🎙️ [WebRTCManager] systemMuteChanged → \(muted ? "MUTED" : "UNMUTED")")

            // Zabráň slučke – označ že ide o systémový toggle
            self.isReactingToSystemMute = true
            self.setMicrophoneEnabled(!muted, source: "CallKit")
            self.isReactingToSystemMute = false
        }

        print("🧩 [WebRTCManager] Initialized with CallKit mute observer")
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        let session = AVAudioSession.sharedInstance()
        let usingSpeaker = session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        DispatchQueue.main.async {
            self.onSpeakerChanged?(usingSpeaker)
        }
    }

    // MARK: - Mute / Unmute
    func setMicrophoneEnabled(_ enabled: Bool, source: String = "UI") {
        // ak už sme v rovnakom stave, nič nerob
        guard desiredMicEnabled != enabled else {
            print("⚪️ [WebRTCManager] Mic already \(enabled ? "enabled" : "muted"), ignoring (\(source))")
            return
        }

        desiredMicEnabled = enabled
        print("🎙️ [WebRTCManager] setMicrophoneEnabled(\(enabled)) — source=\(source)")

        if let track = audioTrack {
            track.isEnabled = enabled
            print(enabled ? "🎧 [WebRTCManager] Local track UNMUTED" : "🤫 [WebRTCManager] Local track MUTED")
        }

        peer?.senders.forEach { sender in
            if let t = sender.track, t.kind == "audio" {
                t.isEnabled = enabled
                print(enabled ? "🎤 [WebRTCManager] Sender track UNMUTED" : "🤐 [WebRTCManager] Sender track MUTED")
            }
        }

        // 🔄 Aktualizuj UI, ale len ak to NEPRIŠLO z CallKitu
        if !isReactingToSystemMute {
            DispatchQueue.main.async {
                self.onMuteChanged?(!enabled)
            }
        }
        print("🎧 Senders count: \(peer?.senders.count ?? 0)")
        for s in peer?.senders ?? [] {
            print("  ↳ sender.kind=\(s.track?.kind ?? "nil"), enabled=\(s.track?.isEnabled ?? false)")
        }

    }

    // MARK: - Audio Session
    func activateAudioSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord,
                               mode: .voiceChat,
                               options: [.allowBluetooth, .defaultToSpeaker])
            try s.setPreferredSampleRate(48000)
            try s.setPreferredIOBufferDuration(0.01)
            try s.setActive(true)
            print("🎚️ [WebRTCManager] AVAudioSession active (custom UI)")
        } catch {
            print("❌ [WebRTCManager] AVAudioSession activation error: \(error.localizedDescription)")
        }
    }

    // MARK: - Peer Setup
    private func ensurePeer() {
        if peer != nil { return }

        let cfg = RTCConfiguration()
        cfg.iceServers = iceServers
        cfg.sdpSemantics = .unifiedPlan
        cfg.continualGatheringPolicy = .gatherContinually

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: ["DtlsSrtpKeyAgreement": "true"]
        )

        peer = factory.peerConnection(with: cfg, constraints: constraints, delegate: self)

        // Lokálny audio track
        let source = factory.audioSource(with: nil)
        audioTrack = factory.audioTrack(with: source, trackId: "audio0")
        audioTrack.isEnabled = desiredMicEnabled

        print("🎙️ [WebRTCManager] Created peer (mic=\(desiredMicEnabled))")

        // ✅ Správne pridanie audio tracku bez duplicitného transceivera
        if let sender = peer.add(audioTrack, streamIds: ["stream0"]) {
            print("🎤 [WebRTCManager] Local audio track attached to peer (sender=\(sender))")
        } else {
            print("⚠️ [WebRTCManager] Failed to add local audio track to peer")
        }
    }


    func leave() {
        print("🔚 [WebRTCManager] leave() — closing peer")
        peer?.close()
        peer = nil
        remoteAudioTrack = nil
    }

    // MARK: - Caller → Offer
    func startCall() {
        print("📞 [WebRTCManager] startCall()")

        // 1️⃣ Aktivuj audio session skôr, než sa vytvorí peer
        activateAudioSession()

        // 2️⃣ Priprav lokálny mikrofón a peer — s malým oneskorením
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.ensurePeer()

            // 💡 overenie, že audio track naozaj existuje
            if let track = self.audioTrack {
                print("🎤 [WebRTCManager] Local audio track prepared (enabled=\(track.isEnabled))")
            } else {
                print("⚠️ [WebRTCManager] Local audio track is nil after ensurePeer()!")
            }

            // 3️⃣ Až teraz vytvor offer
            let constraints = RTCMediaConstraints(
                mandatoryConstraints: ["OfferToReceiveAudio": "true"],
                optionalConstraints: nil
            )

            self.peer.offer(for: constraints) { [weak self] sdp, err in
                guard let self, let sdp else {
                    print("❌ [WebRTCManager] offer error: \(err?.localizedDescription ?? "unknown")")
                    return
                }

                self.peer.setLocalDescription(sdp) { _ in
                    let callId = UserDefaults.standard.string(forKey: "activeCallId") ?? UUID().uuidString
                    self.signaling.sendOffer(sdp: sdp.sdp, callId: callId)
                    print("📤 [WebRTCManager] Offer sent successfully")
                }
            }
        }
    }


    func reactivateAfterCallKit() {
        print("🎚️ [WebRTCManager] reactivateAfterCallKit() → mic=\(desiredMicEnabled)")
        activateAudioSession()
        audioTrack?.isEnabled = desiredMicEnabled
    }

    // MARK: - Remote Handling
    private func handleRemoteOffer(_ sdpString: String) {
        ensurePeer()
        let sdp = RTCSessionDescription(type: .offer, sdp: sdpString)
        peer.setRemoteDescription(sdp) { [weak self] _ in
            guard let self else { return }

            for cand in self.pendingRemoteCandidates {
                self.peer.add(cand)
            }
            self.pendingRemoteCandidates.removeAll()

            let c = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true"], optionalConstraints: nil)
            self.peer.answer(for: c) { ans, err in
                guard let ans else {
                    print("❌ [WebRTCManager] answer error: \(err?.localizedDescription ?? "unknown")")
                    return
                }
                self.peer.setLocalDescription(ans) { _ in
                    let callId = UserDefaults.standard.string(forKey: "activeCallId") ?? UUID().uuidString
                    self.signaling.sendAnswer(sdp: ans.sdp, callId: callId)
                }
            }
        }
    }

    private func handleRemoteAnswer(_ sdpString: String) {
        let sdp = RTCSessionDescription(type: .answer, sdp: sdpString)
        peer.setRemoteDescription(sdp) { [weak self] _ in
            guard let self else { return }
            for cand in self.pendingRemoteCandidates {
                self.peer.add(cand)
            }
            self.pendingRemoteCandidates.removeAll()
        }
    }

    private func handleRemoteCandidate(_ c: String, mLine: Int, mid: String?) {
        let ice = RTCIceCandidate(sdp: c, sdpMLineIndex: Int32(mLine), sdpMid: mid)
        if peer.remoteDescription == nil {
            print("💾 [WebRTCManager] Storing ICE candidate (remoteDescription not ready)")
            pendingRemoteCandidates.append(ice)
        } else {
            peer.add(ice)
        }
    }

    private func wireSignalingCallbacks() {
        signaling.onOffer = { [weak self] sdp in self?.handleRemoteOffer(sdp) }
        signaling.onAnswer = { [weak self] sdp in self?.handleRemoteAnswer(sdp) }
        signaling.onCandidate = { [weak self] cand, idx, mid in
            self?.handleRemoteCandidate(cand, mLine: idx, mid: mid)
        }
    }
}

// MARK: - RTCPeerConnectionDelegate
extension WebRTCManager: RTCPeerConnectionDelegate {
    func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}

    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        print("🌐 [WebRTCManager] ICE state → \(newState.rawValue)")
        if newState == .connected {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setMode(.default)
                    print("🔊 [WebRTCManager] AVAudioSession mode reset (CallKit fix)")
                } catch {
                    print("❌ [WebRTCManager] AVAudioSession setMode error: \(error.localizedDescription)")
                }
            }
        }
    }

    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let callId = UserDefaults.standard.string(forKey: "activeCallId") ?? UUID().uuidString
        signaling.sendCandidate(
            candidate: candidate.sdp,
            sdpMLineIndex: Int(candidate.sdpMLineIndex),
            sdpMid: candidate.sdpMid,
            callId: callId
        )
    }
    func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ pc: RTCPeerConnection,
                        didAdd rtpReceiver: RTCRtpReceiver,
                        streams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCAudioTrack {
            print("🎧 [WebRTCManager] Remote audio track received")
            remoteAudioTrack = track
            remoteAudioTrack?.isEnabled = true
        }
    }
}
