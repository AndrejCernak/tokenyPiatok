import Foundation
import WebRTC
import AVFoundation

// MARK: - Custom enum (aby CallController nemusel importovať WebRTC)

enum CallConnectionState: String {
    case new
    case checking
    case connected
    case disconnected
    case failed
    case closed
}

extension RTCIceConnectionState {
    var asCallConnectionState: CallConnectionState {
        switch self {
        case .new: return .new
        case .checking: return .checking
        case .connected, .completed: return .connected
        case .disconnected: return .disconnected
        case .failed: return .failed
        case .closed: return .closed
        @unknown default: return .new
        }
    }
}

final class WebRTCManager: NSObject {
    private var factory: RTCPeerConnectionFactory!
    private var peer: RTCPeerConnection!
    private var audioTrack: RTCAudioTrack!
    private var remoteAudioTrack: RTCAudioTrack?
    private let signaling: SignalingClient
    private var pendingRemoteCandidates: [RTCIceCandidate] = []

    var onSpeakerChanged: ((Bool) -> Void)?
    var onMuteChanged: ((Bool) -> Void)?
    /// 🔥 NEW: Callback pre CallController, hlási zmeny ICE connection state
    var onIceConnectionStateChanged: ((CallConnectionState) -> Void)?

    private var desiredMicEnabled: Bool = true
    private var didMarkStartDate = false
    private var isReactingToSystemMute = false

    private let iceServers = [
        RTCIceServer(urlStrings: [
            "stun:stun.l.google.com:19302",
            "stun:stun1.l.google.com:19302"
        ])
    ]

    var currentPeer: RTCPeerConnection? { peer }

    static func prewarm() {
        print("🚀 [WebRTCManager] Prewarm starting…")
        RTCInitializeSSL()
        RTCDispatcher.dispatchAsync(on: .typeAudioSession) {
            let audioSession = RTCAudioSession.sharedInstance()
            audioSession.lockForConfiguration()
            let configuration = RTCAudioSessionConfiguration.webRTC()
            configuration.categoryOptions = [
                .allowBluetoothA2DP,
                .duckOthers,
                .allowBluetooth
            ]
            try? audioSession.setConfiguration(configuration)
            audioSession.unlockForConfiguration()
            print("✅ [WebRTCManager] RTCAudioSession configured")
        }
        let _ = RTCPeerConnectionFactory()
        print("✅ [WebRTCManager] Prewarm complete")
    }

    init(signaling: SignalingClient) {
        self.signaling = signaling
        super.init()
        RTCInitializeSSL()
        factory = RTCPeerConnectionFactory()
        wireSignalingCallbacks()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            forName: .systemMuteChanged,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self else { return }
            guard let muted = notif.userInfo?["muted"] as? Bool else { return }
            self.isReactingToSystemMute = true
            self.setMicrophoneEnabled(!muted, source: "CallKit")
            self.isReactingToSystemMute = false
        }

        print("🧩 [WebRTCManager] Initialized")
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        let session = AVAudioSession.sharedInstance()
        let usingSpeaker = session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        DispatchQueue.main.async {
            self.onSpeakerChanged?(usingSpeaker)
        }
    }

    func setMicrophoneEnabled(_ enabled: Bool, source: String = "UI") {
        guard desiredMicEnabled != enabled else { return }
        desiredMicEnabled = enabled
        audioTrack?.isEnabled = enabled
        peer?.senders.forEach { sender in
            if let t = sender.track, t.kind == "audio" {
                t.isEnabled = enabled
            }
        }
        if !isReactingToSystemMute {
            DispatchQueue.main.async {
                self.onMuteChanged?(!enabled)
            }
        }
    }

    func activateAudioSession() {
        // CallKit owns the session; nothing to force here
    }

    func getCurrentAudioOutput() -> String {
        let session = AVAudioSession.sharedInstance()
        if let firstOutput = session.currentRoute.outputs.first {
            return "\(firstOutput.portType.rawValue) - \(firstOutput.portName)"
        }
        return "Neznámy"
    }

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

        let source = factory.audioSource(with: nil)
        audioTrack = factory.audioTrack(with: source, trackId: "audio0")
        audioTrack.isEnabled = desiredMicEnabled
        peer.add(audioTrack, streamIds: ["stream0"])

        print("✅ [WebRTCManager] Peer created")
    }

    func leave() {
        peer?.close()
        peer = nil
        remoteAudioTrack = nil
        didMarkStartDate = false
        UserDefaults.standard.removeObject(forKey: "callStartDate")
    }

    func startCall() async throws {
        let maxWait = 5.0
        let startTime = Date()
        while !signaling.isConnected {
            if Date().timeIntervalSince(startTime) > maxWait {
                throw NSError(domain: "WebRTCManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Signaling timeout"])
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        await MainActor.run { self.ensurePeer() }

        guard let peer = self.peer else {
            throw NSError(domain: "WebRTCManager", code: -3)
        }

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: ["OfferToReceiveAudio": "true"],
            optionalConstraints: nil
        )

        return try await withCheckedThrowingContinuation { continuation in
            peer.offer(for: constraints) { [weak self] sdp, err in
                guard let self else {
                    continuation.resume(throwing: NSError(domain: "WebRTCManager", code: -4))
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: err ?? NSError(domain: "WebRTCManager", code: -5))
                    return
                }
                peer.setLocalDescription(sdp) { setErr in
                    if let setErr {
                        continuation.resume(throwing: setErr)
                        return
                    }
                    let callId = UserDefaults.standard.string(forKey: "activeCallId") ?? UUID().uuidString
                    self.signaling.sendOffer(sdp: sdp.sdp, callId: callId)
                    continuation.resume()
                }
            }
        }
    }

    func reactivateAfterCallKit() {
        audioTrack?.isEnabled = desiredMicEnabled
    }

    private func handleRemoteOffer(_ sdpString: String) {
        if let existingPeer = self.peer {
            let state = existingPeer.signalingState
            let iceState = existingPeer.iceConnectionState
            if iceState == .connected || iceState == .checking {
                print("⚠️ [WebRTCManager] Active connection, ignoring offer")
                return
            }
            if state == .haveLocalOffer {
                print("⚠️ [WebRTCManager] Have local offer, ignoring remote")
                return
            }
        } else {
            DispatchQueue.main.sync { self.ensurePeer() }
        }

        guard let peer = self.peer else { return }

        let sdp = RTCSessionDescription(type: .offer, sdp: sdpString)
        peer.setRemoteDescription(sdp) { [weak self] setErr in
            guard let self else { return }
            if let setErr {
                print("❌ [WebRTCManager] setRemoteDescription failed: \(setErr.localizedDescription)")
                return
            }
            for cand in self.pendingRemoteCandidates {
                self.peer.add(cand)
            }
            self.pendingRemoteCandidates.removeAll()

            let c = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true"], optionalConstraints: nil)
            self.peer.answer(for: c) { ans, err in
                guard let ans else { return }
                self.peer.setLocalDescription(ans) { _ in
                    let callId = UserDefaults.standard.string(forKey: "activeCallId") ?? UUID().uuidString
                    self.signaling.sendAnswer(sdp: ans.sdp, callId: callId)
                }
            }
        }
    }

    private func handleRemoteAnswer(_ sdpString: String) {
        guard let peer = self.peer else { return }
        if peer.signalingState != .haveLocalOffer { return }

        let sdp = RTCSessionDescription(type: .answer, sdp: sdpString)
        peer.setRemoteDescription(sdp) { [weak self] setErr in
            guard let self else { return }
            if setErr != nil { return }
            for cand in self.pendingRemoteCandidates {
                self.peer.add(cand)
            }
            self.pendingRemoteCandidates.removeAll()
        }
    }

    private func handleRemoteCandidate(_ c: String, mLine: Int, mid: String?) {
        let ice = RTCIceCandidate(sdp: c, sdpMLineIndex: Int32(mLine), sdpMid: mid)
        guard let peer = self.peer else {
            pendingRemoteCandidates.append(ice)
            return
        }
        if peer.remoteDescription == nil {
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
        print("🌐 [WebRTCManager] ICE → \(newState.rawValue)")

        DispatchQueue.main.async {
            self.onIceConnectionStateChanged?(newState.asCallConnectionState)
        }

        // 🔥 Zapnúť WebRTC audio engine AŽ keď je hovor naozaj prepojený
        // Predtým by „ukradol" audio output od ringback-u
        if newState == .connected || newState == .completed {
            RTCDispatcher.dispatchAsync(on: .typeAudioSession) {
                let rtcSession = RTCAudioSession.sharedInstance()
                rtcSession.lockForConfiguration()
                rtcSession.isAudioEnabled = true
                rtcSession.unlockForConfiguration()
                print("🔊 [WebRTCManager] Audio engine ENABLED (ICE connected)")
            }

            if !self.didMarkStartDate {
                self.didMarkStartDate = true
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
