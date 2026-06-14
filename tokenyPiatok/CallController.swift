import Foundation
import Combine
import AVFoundation
import WebRTC

// MARK: - Call State

enum CallState: Equatable {
    case idle
    case dialing(peerName: String, peerId: String)        // Outgoing, čakám na accept
    case connecting(peerName: String, peerId: String)     // SDP/ICE prebieha
    case active(peerName: String, peerId: String, startedAt: Date)
    case ended
}

// MARK: - CallController

@MainActor
final class CallController: ObservableObject {
    static let shared = CallController()

    // MARK: Published State (UI binding)
    @Published private(set) var callState: CallState = .idle
    @Published var isMuted: Bool = false
    @Published var isSpeakerOn: Bool = false
    @Published var showCallScreen: Bool = false
    @Published var showCallFailedAlert: Bool = false
    @Published var callFailedReason: String?

    // MARK: Internals
    private let callManager = CallManager.shared
    private let signaling = SignalingClient.shared
    private var rtc: WebRTCManager?
    private var callUUID: UUID?
    private var currentCallId: String?
    private var currentUserId: String?
    private var currentUserName: String?
    private var pushPrepTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var didBootstrap = false

    private let apiBase = "https://bcservices.f.frappe.cloud/api/method/bcservices.api"

    // MARK: Computed (used by views)
    var isInCall: Bool {
        switch callState {
        case .idle, .ended: return false
        default: return true
        }
    }

    var callActive: Bool {
        if case .active = callState { return true }
        return false
    }

    var calling: Bool {
        switch callState {
        case .dialing, .connecting: return true
        default: return false
        }
    }

    var peerName: String {
        switch callState {
        case .dialing(let n, _), .connecting(let n, _), .active(let n, _, _): return n
        default: return ""
        }
    }

    var peerId: String {
        switch callState {
        case .dialing(_, let id), .connecting(_, let id), .active(_, let id, _): return id
        default: return ""
        }
    }

    private init() {}

    // MARK: - Bootstrap (raz po prihlásení, idempotentné)

    func bootstrap(userId: String, userName: String) {
        currentUserId = userId
        currentUserName = userName
        UserDefaults.standard.set(userId, forKey: "currentUserId")
        UserDefaults.standard.set(userName, forKey: "currentUserName")

        if !didBootstrap {
            didBootstrap = true
            setupCallKitHandlers()
            wireSignalingCallbacks()
            print("🚀 [CallController] Bootstrap done for \(userId)")
        }

        if !isInCall {
            signaling.start(username: userId)
        }
    }

    /// Pre cold start z VoIP push, kde relácia ešte nie je načítaná.
    func bootstrapFromPersistedIfNeeded() {
        guard !didBootstrap else { return }
        guard let userId = UserDefaults.standard.string(forKey: "currentUserId") else { return }
        let userName = UserDefaults.standard.string(forKey: "currentUserName") ?? "User"
        bootstrap(userId: userId, userName: userName)
    }

    // MARK: - CallKit handlers

    private func setupCallKitHandlers() {
        callManager.onAnswer = { [weak self] in
            Task { @MainActor in await self?.handleIncomingAccepted() }
        }
        callManager.onEnd = { [weak self] in
            Task { @MainActor in await self?.endCallInternal(remote: false, sendSignal: false) }
        }
        callManager.onSendHangup = { [weak self] in
            guard let self, let callId = self.currentCallId else { return }
            self.signaling.sendHangup(callId: callId)
        }
        callManager.onAudioActivated = { [weak self] in
            guard let self else { return }
            self.rtc?.reactivateAfterCallKit()
            if case .dialing = self.callState {
                AudioManager.shared.playRingback()
            }
        }
        callManager.onAudioRouteChanged = { [weak self] isSpeaker in
            Task { @MainActor in self?.isSpeakerOn = isSpeaker }
        }
    }

    private func wireSignalingCallbacks() {
        // onOffer/onAnswer/onCandidate vlastní WebRTCManager — tu ich nenastavujeme.
        signaling.onCallAccepted = { [weak self] _ in
            Task { @MainActor in await self?.onPeerAccepted() }
        }
        signaling.onCallEnded = { [weak self] _ in
            Task { @MainActor in await self?.endCallInternal(remote: true, sendSignal: false) }
        }
    }

    // MARK: - Outgoing Call

    func startOutgoingCall(toUserId: String, peerName: String) async {
        guard let userId = currentUserId, let userName = currentUserName else {
            print("❌ [CallController] startOutgoing — missing user")
            showCallFailedAlert = true
            return
        }
        guard !isInCall else {
            print("⚠️ [CallController] startOutgoing — already in call")
            return
        }

        print("📞 [CallController] Outgoing → \(peerName) (\(toUserId))")

        let uuid = UUID()
        callUUID = uuid
        UserDefaults.standard.set(uuid.uuidString, forKey: "activeCallUUID")

        callState = .dialing(peerName: peerName, peerId: toUserId)
        showCallScreen = true
        UserDefaults.standard.set(peerName, forKey: "otherPartyName")
        UserDefaults.standard.removeObject(forKey: "callStartDate")

        callManager.startCall(uuid: uuid, handle: peerName)
        callManager.reportOutgoingCallConnecting(uuid: uuid)

        do {
            let callId = try await requestCallStart(callerId: userId, callerName: userName, calleeId: toUserId)
            currentCallId = callId
            UserDefaults.standard.set(callId, forKey: "activeCallId")
            UserDefaults.standard.set(toUserId, forKey: "activeCallPeerId")

            ensureRTC()

            let joined = await signaling.enterCallRoom(callId: callId)
            guard joined else {
                callFailedReason = "Nepodarilo sa pripojiť k serveru"
                throw NSError(domain: "CallController", code: -20)
            }

            signaling.sendCall(callId: callId, callerName: userName)
            print("✅ [CallController] Call signal sent")
            startConnectTimeout(seconds: 30)

        } catch {
            print("❌ [CallController] Outgoing failed: \(error.localizedDescription)")
            showCallFailedAlert = true
            await endCallInternal(remote: false, sendSignal: false)
        }
    }

    // MARK: - Incoming Call (CallKit answer)

    private func handleIncomingAccepted() async {
        print("📞 [CallController] Incoming accepted")
        AudioManager.shared.stopRingback()

        bootstrapFromPersistedIfNeeded()

        guard let userId = currentUserId ?? UserDefaults.standard.string(forKey: "currentUserId") else {
            callFailedReason = "Chýba userId"
            showCallFailedAlert = true
            forceEndCallKit()
            return
        }
        guard let callId = UserDefaults.standard.string(forKey: "activeCallId") else {
            callFailedReason = "Chýba callId"
            showCallFailedAlert = true
            forceEndCallKit()
            return
        }

        let callerName = UserDefaults.standard.string(forKey: "otherPartyName") ?? "Volajúci"
        let callerId = UserDefaults.standard.string(forKey: "incomingCallerId") ?? ""
        UserDefaults.standard.set(callerId, forKey: "activeCallPeerId")
        if currentUserId == nil { currentUserId = userId }

        currentCallId = callId
        callState = .connecting(peerName: callerName, peerId: callerId)
        showCallScreen = true

        // Počkaj na pred-pripojenie z push (ak beží), nech accept ide do správnej miestnosti.
        if let task = pushPrepTask {
            await task.value
            pushPrepTask = nil
        }

        ensureRTC()
        rtc?.activateAudioSession()

        let joined = await signaling.enterCallRoom(callId: callId)
        guard joined else {
            callFailedReason = "Server nedostupný"
            showCallFailedAlert = true
            await endCallInternal(remote: false, sendSignal: false)
            return
        }

        signaling.sendAccept(callId: callId)
        print("✅ [CallController] Accept sent")
        startConnectTimeout(seconds: 30)
    }

    // MARK: - Hangup

    func hangup() {
        print("🔚 [CallController] hangup() requested")
        if let uuid = activeUUID() {
            callManager.endCall(uuid: uuid) // CallKit → onEnd → endCallInternal
        } else {
            Task { await endCallInternal(remote: false, sendSignal: true) }
        }
    }

    // MARK: - Mute / Speaker

    func toggleMute() {
        isMuted.toggle()
        rtc?.setMicrophoneEnabled(!isMuted)
    }

    func setSpeaker(_ enabled: Bool) {
        callManager.setSpeakerEnabled(enabled)
    }

    // MARK: - WebRTC setup

    private func ensureRTC() {
        if rtc != nil { return }
        let manager = WebRTCManager(signaling: signaling)
        rtc = manager
        manager.onSpeakerChanged = { [weak self] enabled in
            Task { @MainActor in self?.isSpeakerOn = enabled }
        }
        manager.onMuteChanged = { [weak self] muted in
            Task { @MainActor in self?.isMuted = muted }
        }
        manager.onIceConnectionStateChanged = { [weak self] state in
            Task { @MainActor in self?.handleIceState(state) }
        }
    }

    private func handleIceState(_ state: CallConnectionState) {
        print("🌐 [CallController] ICE state → \(state)")
        switch state {
        case .connected:
            transitionToActive()
        case .failed, .closed:
            Task { await endCallInternal(remote: true, sendSignal: false) }
        default:
            break
        }
    }

    private func transitionToActive() {
        switch callState {
        case .dialing(let n, let id), .connecting(let n, let id):
            let now = Date()
            callState = .active(peerName: n, peerId: id, startedAt: now)
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: "callStartDate")
            NotificationCenter.default.post(name: Notification.Name("CallStartDateSet"), object: nil)
            AudioManager.shared.stopRingback()
            if let uuid = callUUID {
                callManager.reportOutgoingCallConnected(uuid: uuid)
            }
            cancelConnectTimeout()
            print("✅ [CallController] CALL ACTIVE")
        case .active:
            break
        default:
            print("⚠️ [CallController] Cannot go active from \(callState)")
        }
    }

    // MARK: - Caller: peer accepted → create offer

    private func onPeerAccepted() async {
        print("🎉 [CallController] Peer accepted — creating WebRTC offer")
        AudioManager.shared.stopRingback()
        rtc?.activateAudioSession()
        try? await Task.sleep(nanoseconds: 200_000_000)
        do {
            try await rtc?.startCall()
            print("✅ [CallController] Offer sent")
        } catch {
            print("❌ [CallController] startCall failed: \(error)")
            showCallFailedAlert = true
            await endCallInternal(remote: false, sendSignal: true)
        }
    }

    // MARK: - End / cleanup

    private func endCallInternal(remote: Bool, sendSignal: Bool) async {
        print("🔚 [CallController] endCallInternal remote=\(remote), sendSignal=\(sendSignal)")
        cancelConnectTimeout()

        let callId = currentCallId ?? UserDefaults.standard.string(forKey: "activeCallId") ?? ""

        if sendSignal && !callId.isEmpty {
            signaling.sendHangup(callId: callId)
        }
        if !callId.isEmpty {
            sendEndToBackend(callId: callId)
        }

        if !remote, let uuid = activeUUID() {
            callManager.endCall(uuid: uuid)
        }
        if remote, let uuid = activeUUID() {
            callManager.reportCallEnded(uuid: uuid, reason: .remoteEnded)
        }

        rtc?.leave()
        rtc = nil
        AudioManager.shared.stopRingback()
        AudioManager.shared.resetAudioSession()

        // Daj hangupu chvíľu doletieť, potom vráť socket do idle miestnosti.
        try? await Task.sleep(nanoseconds: 400_000_000)
        signaling.leaveCallRoom()

        callState = .ended
        showCallScreen = false
        isMuted = false
        isSpeakerOn = false
        callUUID = nil
        currentCallId = nil

        for key in ["activeCallId", "activeCallUUID", "activeCallPeerId", "otherPartyName", "incomingCallerId", "callStartDate"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        NotificationCenter.default.post(name: .init("RefreshBalance"), object: nil)

        try? await Task.sleep(nanoseconds: 300_000_000)
        if case .ended = callState { callState = .idle }
    }

    private func forceEndCallKit() {
        if let uuid = activeUUID() { callManager.endCall(uuid: uuid) }
    }

    // MARK: - Watchdog

    private func startConnectTimeout(seconds: Int) {
        cancelConnectTimeout()
        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            guard let self else { return }
            await MainActor.run {
                if !self.callActive && self.isInCall {
                    print("⚠️ Connect timeout after \(seconds)s")
                    self.callFailedReason = "Spojenie sa nenadviazalo (\(seconds)s)"
                    self.showCallFailedAlert = true
                    Task { await self.endCallInternal(remote: false, sendSignal: true) }
                }
            }
        }
    }

    private func cancelConnectTimeout() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
    }

    // MARK: - Helpers

    private func activeUUID() -> UUID? {
        if let u = callUUID { return u }
        if let s = UserDefaults.standard.string(forKey: "activeCallUUID"), let u = UUID(uuidString: s) { return u }
        return nil
    }

    private func requestCallStart(callerId: String, callerName: String, calleeId: String) async throws -> String {
        guard let url = URL(string: "\(apiBase).call.start") else { throw NSError(domain: "CallController", code: -1) }
        guard var req = AuthManager.shared.authorizedRequest(url: url, method: "POST") else {
            throw NSError(domain: "CallController", code: -2)
        }

        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "callerId": callerId, "callerName": callerName, "advisorId": calleeId
        ])

        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = json["message"] as? [String: Any] else {
            throw NSError(domain: "CallController", code: -3)
        }
        if let success = msg["success"] as? Bool, !success {
            throw NSError(domain: "CallController", code: -4, userInfo: [NSLocalizedDescriptionKey: "Call rejected by server"])
        }
        guard let callId = msg["callId"] as? String else { throw NSError(domain: "CallController", code: -5) }
        return callId
    }

    private func sendEndToBackend(callId: String) {
        Task {
            guard let url = URL(string: "\(apiBase).call.end"),
                  var req = AuthManager.shared.authorizedRequest(url: url, method: "POST") else { return }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["callId": callId])
            _ = try? await URLSession.shared.data(for: req)
        }
    }
}

// MARK: - Push notification handling

extension CallController {
    /// Volá sa z PushRegistryManager keď príde VoIP push. Pred-pripojí signaling
    /// do hovorovej miestnosti, aby bol accept rýchly.
    func prepareForIncomingPush(callId: String, callerName: String, callerId: String) {
        bootstrapFromPersistedIfNeeded()
        guard UserDefaults.standard.string(forKey: "currentUserId") != nil else {
            print("⚠️ [CallController] No persisted userId — cannot pre-connect")
            return
        }

        UserDefaults.standard.set(callId, forKey: "activeCallId")
        UserDefaults.standard.set(callerName, forKey: "otherPartyName")
        UserDefaults.standard.set(callerId, forKey: "incomingCallerId")

        pushPrepTask = Task {
            let ok = await SignalingClient.shared.enterCallRoom(callId: callId)
            print(ok ? "✅ [CallController] Pre-connected for incoming push"
                     : "⚠️ [CallController] Pre-connect timed out, accept will retry")
        }
    }
}
