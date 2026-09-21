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
        case .count: return .new     // interná hodnota knižnice, nie reálny stav
        @unknown default: return .new
        }
    }
}

/// Mesh WebRTC: jedno peer connection PRE KAŽDÉHO účastníka hovoru.
/// 1:1 hovor je len konferencia s jedným peerom — logika je rovnaká.
///
/// Pravidlo proti glare (súčasné offery z oboch strán): ponuku posiela vždy ten
/// účastník, ktorého e-mail je v abecednom poradí menší. Spojenie sa spúšťa až
/// keď je druhá strana naozaj v hovore (ohlási sa cez `conf-state`), nie keď
/// len vstúpi do miestnosti — počas zvonenia totiž ešte nemá WebRTC vrstvu.
final class WebRTCManager: NSObject {
    private var factory: RTCPeerConnectionFactory!
    private var audioSource: RTCAudioSource!
    private let signaling: SignalingClient

    /// peerId (email) -> spojenie
    private var links: [String: PeerLink] = [:]
    private let stateQueue = DispatchQueue(label: "WebRTCManager.state")

    var onSpeakerChanged: ((Bool) -> Void)?
    var onMuteChanged: ((Bool) -> Void)?
    /// Zmena ICE stavu KONKRÉTNEHO peera (peerId, stav).
    var onPeerIceStateChanged: ((String, CallConnectionState) -> Void)?

    private var desiredMicEnabled: Bool = true
    private var isReactingToSystemMute = false
    private var didEnableAudioEngine = false
    private var muteObserver: NSObjectProtocol?

    private let iceServers = [
        RTCIceServer(urlStrings: [
            "stun:stun.l.google.com:19302",
            "stun:stun1.l.google.com:19302",
            "stun:stun.relay.metered.ca:80"
        ]),
        RTCIceServer(
            urlStrings: [
                "turn:standard.relay.metered.ca:80",
                "turn:standard.relay.metered.ca:80?transport=tcp",
                "turn:standard.relay.metered.ca:443",
                "turns:standard.relay.metered.ca:443?transport=tcp"
            ],
            username: "29c3633f2f10ccbea1df08eb",
            credential: "88SX8wyDHLS8MiBQ"
        )
    ]

    // MARK: - Lifecycle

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
        audioSource = factory.audioSource(with: nil)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )

        muteObserver = NotificationCenter.default.addObserver(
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

        print("🧩 [WebRTCManager] Initialized (mesh)")
    }

    deinit {
        // Blokový observer sa cez removeObserver(self) NEodhlási — bez tohto by
        // po každom hovore ostal visieť ďalší.
        if let token = muteObserver {
            NotificationCenter.default.removeObserver(token)
        }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Audio route / mic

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
        stateQueue.sync {
            for link in links.values {
                link.localTrack.isEnabled = enabled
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

    func reactivateAfterCallKit() {
        stateQueue.sync {
            for link in links.values {
                link.localTrack.isEnabled = desiredMicEnabled
            }
        }
    }

    func getCurrentAudioOutput() -> String {
        let session = AVAudioSession.sharedInstance()
        if let firstOutput = session.currentRoute.outputs.first {
            return "\(firstOutput.portType.rawValue) - \(firstOutput.portName)"
        }
        return "Neznámy"
    }

    // MARK: - Mesh API

    /// Nadviaže spojenie s jedným účastníkom.
    ///
    /// `sendOffer` rozhoduje, či ponuku posielame my — určuje sa deterministicky
    /// porovnaním e-mailov, takže ju vždy posiela práve JEDNA strana. Predtým
    /// posielal ponuku ten, kto sa pripojil do miestnosti; ak druhá strana v tej
    /// chvíli ešte len zvonila, ponuku zahodila a spojenie sa už nikdy nenadviazalo
    /// (v konferencii sa tak dvaja účastníci navzájom nepočuli).
    func connect(to peerId: String, sendOffer: Bool) async throws {
        let maxWait = 5.0
        let startTime = Date()
        while !signaling.isConnected {
            if Date().timeIntervalSince(startTime) > maxWait {
                throw NSError(domain: "WebRTCManager", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "Signaling timeout"])
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        let link = ensureLink(for: peerId)
        guard sendOffer else { return }

        // Práve odpovedáme na ich ponuku — vlastnú neposielaj.
        if link.isAnsweringRemoteOffer { return }

        if let pc = link.pc {
            // Druhá strana už odpovedala (alebo sama ponúkla) — nič nerob.
            if pc.remoteDescription != nil { return }
            // Ponuku sme poslali nedávno — daj jej čas doletieť a nechaj druhú
            // stranu odpovedať. Príliš krátke okno spôsobovalo, že sme spojenie
            // búrali skôr, než odpoveď stihla doraziť.
            if let sentAt = link.lastOfferSentAt, Date().timeIntervalSince(sentAt) < 8 { return }
            if pc.localDescription != nil {
                // Ponuku sme poslali, ale odpoveď nikdy neprišla — druhá strana
                // vtedy ešte zvonila a zahodila ju. Spojenie postavíme odznova.
                print("♻️ [WebRTCManager] Re-offering to \(peerId) (predchádzajúca ponuka ostala bez odpovede)")
                removePeer(peerId)
                try await createAndSendOffer(ensureLink(for: peerId))
                return
            }
        }
        try await createAndSendOffer(link)
    }

    /// Máme s daným účastníkom nadviazané (alebo rozbehnuté) spojenie?
    func hasLink(to peerId: String) -> Bool {
        stateQueue.sync { links[peerId] != nil }
    }

    /// Odstráni spojenie s jedným účastníkom (odišiel z konferencie).
    func removePeer(_ peerId: String) {
        stateQueue.sync {
            guard let link = links.removeValue(forKey: peerId) else { return }
            link.close()
            print("🔌 [WebRTCManager] Removed peer \(peerId)")
        }
    }

    /// Ukončí všetky spojenia (koniec hovoru).
    func leave() {
        stateQueue.sync {
            for link in links.values { link.close() }
            links.removeAll()
        }
        didEnableAudioEngine = false
        UserDefaults.standard.removeObject(forKey: "callStartDate")
    }

    var connectedPeerIds: [String] {
        stateQueue.sync {
            links.values.filter { $0.iceState == .connected }.map { $0.peerId }
        }
    }

    var activeLinkCount: Int {
        stateQueue.sync { links.count }
    }

    // MARK: - Link management

    private func ensureLink(for peerId: String) -> PeerLink {
        return stateQueue.sync {
            if let existing = links[peerId] { return existing }

            let cfg = RTCConfiguration()
            cfg.iceServers = iceServers
            cfg.sdpSemantics = .unifiedPlan
            cfg.continualGatheringPolicy = .gatherContinually

            let constraints = RTCMediaConstraints(
                mandatoryConstraints: nil,
                optionalConstraints: ["DtlsSrtpKeyAgreement": "true"]
            )

            let track = factory.audioTrack(with: audioSource, trackId: "audio-\(UUID().uuidString.prefix(8))")
            track.isEnabled = desiredMicEnabled

            let link = PeerLink(peerId: peerId, manager: self, localTrack: track)
            let pc = factory.peerConnection(with: cfg, constraints: constraints, delegate: link)!
            link.pc = pc
            pc.add(track, streamIds: ["stream-\(peerId)"])

            links[peerId] = link
            print("✅ [WebRTCManager] Link created for \(peerId)")
            return link
        }
    }

    private func createAndSendOffer(_ link: PeerLink) async throws {
        guard let pc = link.pc else { throw NSError(domain: "WebRTCManager", code: -3) }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: ["OfferToReceiveAudio": "true"],
            optionalConstraints: nil
        )
        return try await withCheckedThrowingContinuation { continuation in
            pc.offer(for: constraints) { [weak self] sdp, err in
                guard let self else {
                    continuation.resume(throwing: NSError(domain: "WebRTCManager", code: -4))
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: err ?? NSError(domain: "WebRTCManager", code: -5))
                    return
                }
                pc.setLocalDescription(sdp) { setErr in
                    if let setErr {
                        continuation.resume(throwing: setErr)
                        return
                    }
                    let callId = UserDefaults.standard.string(forKey: "activeCallId") ?? ""
                    link.lastOfferSentAt = Date()
                    self.signaling.sendOffer(sdp: sdp.sdp, callId: callId, to: link.peerId)
                    print("📤 [WebRTCManager] Offer sent → \(link.peerId)")
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Remote signals

    func handleRemoteOffer(from peerId: String, sdp sdpString: String) {
        let link = ensureLink(for: peerId)
        guard let pc = link.pc else { return }

        // Glare guard: my sme už poslali offer tomuto peerovi — nemalo by nastať
        // (offeruje len novoprichádzajúci), ale pre istotu neodpovedáme.
        if pc.signalingState == .haveLocalOffer {
            print("⚠️ [WebRTCManager] Glare with \(peerId), ignoring remote offer")
            return
        }
        if pc.iceConnectionState == .connected || pc.iceConnectionState == .checking {
            print("⚠️ [WebRTCManager] Active connection with \(peerId), ignoring offer")
            return
        }

        link.isAnsweringRemoteOffer = true
        let sdp = RTCSessionDescription(type: .offer, sdp: sdpString)
        pc.setRemoteDescription(sdp) { [weak self] setErr in
            guard let self else { return }
            if let setErr {
                link.isAnsweringRemoteOffer = false
                print("❌ [WebRTCManager] setRemoteDescription(\(peerId)) failed: \(setErr.localizedDescription)")
                return
            }
            link.drainPendingCandidates()

            let c = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true"], optionalConstraints: nil)
            pc.answer(for: c) { ans, _ in
                guard let ans else { return }
                pc.setLocalDescription(ans) { _ in
                    let callId = UserDefaults.standard.string(forKey: "activeCallId") ?? ""
                    link.isAnsweringRemoteOffer = false
                    self.signaling.sendAnswer(sdp: ans.sdp, callId: callId, to: peerId)
                    print("📤 [WebRTCManager] Answer sent → \(peerId)")
                }
            }
        }
    }

    func handleRemoteAnswer(from peerId: String, sdp sdpString: String) {
        let link = stateQueue.sync { links[peerId] }
        guard let link, let pc = link.pc else { return }
        if pc.signalingState != .haveLocalOffer { return }

        let sdp = RTCSessionDescription(type: .answer, sdp: sdpString)
        pc.setRemoteDescription(sdp) { setErr in
            if setErr == nil {
                link.drainPendingCandidates()
            }
        }
    }

    func handleRemoteCandidate(from peerId: String, _ c: String, mLine: Int, mid: String?) {
        let ice = RTCIceCandidate(sdp: c, sdpMLineIndex: Int32(mLine), sdpMid: mid)
        let link = ensureLink(for: peerId)
        link.addOrQueueCandidate(ice)
    }

    // MARK: - Per-link ICE events (volané z PeerLink)

    fileprivate func linkIceStateChanged(_ peerId: String, _ state: CallConnectionState) {
        print("🌐 [WebRTCManager] ICE(\(peerId)) → \(state.rawValue)")

        DispatchQueue.main.async {
            self.onPeerIceStateChanged?(peerId, state)
        }

        // Audio engine zapíname AŽ pri prvom prepojenom peerovi — skôr by
        // „ukradol" audio výstup ringback-u.
        if state == .connected && !didEnableAudioEngine {
            didEnableAudioEngine = true
            RTCDispatcher.dispatchAsync(on: .typeAudioSession) {
                let rtcSession = RTCAudioSession.sharedInstance()
                rtcSession.lockForConfiguration()
                rtcSession.isAudioEnabled = true
                rtcSession.unlockForConfiguration()
                print("🔊 [WebRTCManager] Audio engine ENABLED (first peer connected)")
            }
        }
    }

    fileprivate func linkGeneratedCandidate(_ peerId: String, _ candidate: RTCIceCandidate) {
        let callId = UserDefaults.standard.string(forKey: "activeCallId") ?? ""
        signaling.sendCandidate(
            candidate: candidate.sdp,
            sdpMLineIndex: Int(candidate.sdpMLineIndex),
            sdpMid: candidate.sdpMid,
            callId: callId,
            to: peerId
        )
    }
}

// MARK: - PeerLink (jedno spojenie s jedným účastníkom)

private final class PeerLink: NSObject {
    let peerId: String
    weak var manager: WebRTCManager?
    var pc: RTCPeerConnection?
    let localTrack: RTCAudioTrack
    private var remoteTrack: RTCAudioTrack?
    private var pendingCandidates: [RTCIceCandidate] = []
    private let candidateLock = NSLock()
    /// Kedy sme naposledy poslali ponuku — bráni zbytočnému opakovaniu.
    var lastOfferSentAt: Date?
    /// Nastavené hneď ako začneme spracúvať ponuku od druhej strany. Bráni tomu,
    /// aby sme jej súčasne poslali vlastnú ponuku (obe by sa navzájom zablokovali).
    var isAnsweringRemoteOffer = false
    private(set) var iceState: CallConnectionState = .new

    init(peerId: String, manager: WebRTCManager, localTrack: RTCAudioTrack) {
        self.peerId = peerId
        self.manager = manager
        self.localTrack = localTrack
        super.init()
    }

    func close() {
        pc?.close()
        pc = nil
        remoteTrack = nil
        candidateLock.lock()
        pendingCandidates.removeAll()
        candidateLock.unlock()
    }

    func addOrQueueCandidate(_ ice: RTCIceCandidate) {
        guard let pc else { return }
        if pc.remoteDescription == nil {
            candidateLock.lock()
            pendingCandidates.append(ice)
            candidateLock.unlock()
        } else {
            pc.add(ice)
        }
    }

    func drainPendingCandidates() {
        guard let pc else { return }
        candidateLock.lock()
        let toAdd = pendingCandidates
        pendingCandidates.removeAll()
        candidateLock.unlock()
        for c in toAdd { pc.add(c) }
    }
}

extension PeerLink: RTCPeerConnectionDelegate {
    func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        iceState = newState.asCallConnectionState
        manager?.linkIceStateChanged(peerId, iceState)
    }

    func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        manager?.linkGeneratedCandidate(peerId, candidate)
    }

    func peerConnection(_ pc: RTCPeerConnection,
                        didAdd rtpReceiver: RTCRtpReceiver,
                        streams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCAudioTrack {
            print("🎧 [WebRTCManager] Remote audio track from \(peerId)")
            remoteTrack = track
            remoteTrack?.isEnabled = true
        }
    }
}
