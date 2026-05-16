import Foundation
import Combine
import Clerk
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
    /// Task spustená v prepareForIncomingPush. handleIncomingAccepted na ňu čaká,
    /// aby accept signál šiel až po tom, čo socket je v správnom roomu.
    private var pushPrepTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var didBootstrap = false

    private let apiBase = "https://bcservices.f.frappe.cloud/api/method/bcservices.api"
    /// Ensure signaling is connected and joined to call room. Retry up to 3×.
    @MainActor
    private func ensureSignalingForCall(callId: String, userId: String) async throws {
        for attempt in 1...3 {
            // Skontroluj aktuálny stav
            if signaling.isConnected, signaling.currentRoomId == callId {
                let healthy = await signaling.ensureHealthy(timeout: 2.5)
                if healthy {
                    wireSignalingCallbacks()
                    print("✅ [CallController] Signaling healthy in call room (attempt \(attempt))")
                    return
                }
            }

            print("🔄 [CallController] Reconnecting signaling (attempt \(attempt)/3)")

            if signaling.isConnected {
                signaling.close()
                await signaling.waitForClose(minDelay: 0.3)
            }

            signaling.connect(roomId: callId, username: userId)
            let joined = await signaling.waitForJoinWithRetry(
                maxAttempts: 3,
                perAttemptTimeout: 12.0
            )

            if joined && signaling.isConnected {
                wireSignalingCallbacks()
                print("✅ [CallController] Signaling joined call room (attempt \(attempt))")
                return
            }

            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        throw NSError(domain: "CallController", code: -100,
                      userInfo: [NSLocalizedDescriptionKey: "Could not connect signaling after 3 attempts"])
    }

    /// Send accept with retry. If signaling drops mid-way, reconnect and try again.
    @MainActor
    private func sendAcceptWithRetry(callId: String, userId: String, maxAttempts: Int) async throws {
        for attempt in 1...maxAttempts {
            // Success path
            if signaling.isConnected, signaling.currentRoomId == callId {
                signaling.sendAccept(callId: callId)
                print("✅ [CallController] Accept sent (attempt \(attempt)/\(maxAttempts))")
                return
            }

            let currentRoom = signaling.currentRoomId ?? "nil"
            print("⚠️ [CallController] Wrong state (isConnected=\(signaling.isConnected), room=\(currentRoom), expected=\(callId)) — force reconnect (attempt \(attempt))")

            // 🔥 FORCE close + reconnect — aj keď isConnected, ale wrong room
            if signaling.isConnected {
                signaling.close()
                await signaling.waitForClose(minDelay: 0.3)
            }

            signaling.connect(roomId: callId, username: userId)
            _ = await signaling.waitForJoinWithRetry(maxAttempts: 2, perAttemptTimeout: 10.0)

            if signaling.isConnected, signaling.currentRoomId == callId {
                signaling.sendAccept(callId: callId)
                print("✅ [CallController] Accept sent after force reconnect (attempt \(attempt))")
                return
            }

            try? await Task.sleep(nanoseconds: 800_000_000)
        }

        let finalState = "isConnected=\(signaling.isConnected), room=\(signaling.currentRoomId ?? "nil"), expected=\(callId)"
        throw NSError(domain: "CallController", code: -101,
                      userInfo: [NSLocalizedDescriptionKey: "5× zlyhalo — \(finalState)"])
    }

    /// Monitor: ak offer od caller-a nepríde za 4s, resend accept. Repeats up to 4× = 16s window.
    @MainActor
    private func startAcceptMonitor(callId: String, userId: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }

            for attempt in 1...4 {
                try? await Task.sleep(nanoseconds: 4_000_000_000)

                // Stop ak sme už mimo connecting state
                guard case .connecting = self.callState else {
                    print("🛑 [CallController] Monitor stopped — state changed")
                    return
                }

                // Stop ak ICE už pracuje (offer prišiel)
                if let pc = self.rtc?.currentPeer, pc.iceConnectionState != .new {
                    print("✅ [CallController] Monitor done — ICE active")
                    return
                }

                print("🔄 [CallController] Monitor: no offer yet, resending accept (\(attempt)/4)")

                do {
                    try await self.ensureSignalingForCall(callId: callId, userId: userId)
                    try await self.sendAcceptWithRetry(callId: callId, userId: userId, maxAttempts: 2)
                } catch {
                    print("❌ [CallController] Monitor retry failed: \(error.localizedDescription)")
                }
            }

            print("⚠️ [CallController] Monitor exhausted all retries")
        }
    }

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
        case .dialing(let n, _), .connecting(let n, _), .active(let n, _, _):
            return n
        default:
            return ""
        }
    }

    var peerId: String {
        switch callState {
        case .dialing(_, let id), .connecting(_, let id), .active(_, let id, _):
            return id
        default:
            return ""
        }
    }

    private init() {}

    // MARK: - Bootstrap (volá sa raz po prihlásení, idempotentné)

    func bootstrap(userId: String, userName: String) {
        currentUserId = userId
        currentUserName = userName
        UserDefaults.standard.set(userId, forKey: "currentUserId")
        UserDefaults.standard.set(userName, forKey: "currentUserName")

        if !didBootstrap {
            didBootstrap = true
            setupCallKitHandlers()
            print("🚀 [CallController] Bootstrap done for \(userId)")
        }

        if !isInCall {
            signaling.connect(roomId: "chat", username: userId)
        }
    }

    /// Pre cold start z VoIP push, kde Clerk ešte nie je loaded
    func bootstrapFromPersistedIfNeeded() {
        guard !didBootstrap else { return }
        guard let userId = UserDefaults.standard.string(forKey: "currentUserId") else { return }
        let userName = UserDefaults.standard.string(forKey: "currentUserName") ?? "User"
        bootstrap(userId: userId, userName: userName)
    }

    // MARK: - CallKit handlers (delegované z CallManager)

    private func setupCallKitHandlers() {
        callManager.onAnswer = { [weak self] in
            Task { @MainActor in
                await self?.handleIncomingAccepted()
            }
        }

        callManager.onEnd = { [weak self] in
            Task { @MainActor in
                await self?.endCallInternal(remote: false, sendSignal: false)
            }
        }

        callManager.onSendHangup = { [weak self] in
            guard let self, let callId = self.currentCallId else { return }
            self.signaling.sendHangup(callId: callId)
        }

        callManager.onAudioActivated = { [weak self] in
            guard let self else { return }
            self.rtc?.reactivateAfterCallKit()

            // 🔥 Spustíme ringback AŽ TERAZ — keď je session reálne aktívna
            // Pre outgoing call: sme v stave .dialing, ešte nemáme accept, nie sme active
            if case .dialing = self.callState {
                print("🎵 [CallController] Audio activated — starting ringback")
                AudioManager.shared.playRingback()
            }
        }

        callManager.onAudioRouteChanged = { [weak self] isSpeaker in
            Task { @MainActor in
                self?.isSpeakerOn = isSpeaker
            }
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

        // Zatvor predchádzajúci socket ak treba
        await signaling.waitForClose(minDelay: 0.2)

        let uuid = UUID()
        callUUID = uuid
        UserDefaults.standard.set(uuid.uuidString, forKey: "activeCallUUID")

        // State + UI
        callState = .dialing(peerName: peerName, peerId: toUserId)
        showCallScreen = true
        UserDefaults.standard.set(peerName, forKey: "otherPartyName")
        UserDefaults.standard.removeObject(forKey: "callStartDate")

        // CallKit
        callManager.startCall(uuid: uuid, handle: peerName)
        callManager.reportOutgoingCallConnecting(uuid: uuid)

        // Outgoing ringback (volajúci počuje, kým druhý prijíma)

        do {
            // POST /call.start
            let callId = try await requestCallStart(callerId: userId, callerName: userName, calleeId: toUserId)
            currentCallId = callId
            UserDefaults.standard.set(callId, forKey: "activeCallId")
            UserDefaults.standard.set(toUserId, forKey: "activeCallPeerId")

            // WebRTC manager
            ensureRTC()

            // Connect to signaling room (callId)
            try await connectSignalingForCall(callId: callId, userId: userId)

            // Send "call" signal
            signaling.sendCall(callId: callId, callerName: userName)
            print("✅ [CallController] Call signal sent")

            // Watchdog — ak za 30s nie sme active, fail
            startConnectTimeout(seconds: 30)

        } catch {
            print("❌ [CallController] Outgoing failed: \(error.localizedDescription)")
            showCallFailedAlert = true
            await endCallInternal(remote: false, sendSignal: false)
        }
    }

    // MARK: - Incoming Call (volá sa keď user accepne v CallKit UI)

    @MainActor
    private func handleIncomingAccepted() async {
        print("📞 [CallController] Incoming accepted")
        AudioManager.shared.stopRingback()

        bootstrapFromPersistedIfNeeded()

        guard let userId = currentUserId ?? UserDefaults.standard.string(forKey: "currentUserId") else {
            callFailedReason = "Step 1: No userId (bootstrap failed)"
            showCallFailedAlert = true
            forceEndCallKit()
            return
        }
        guard let callId = UserDefaults.standard.string(forKey: "activeCallId") else {
            callFailedReason = "Step 2: No callId in UserDefaults"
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

        do {
            if let task = pushPrepTask {
                print("⏳ Awaiting push prep...")
                await task.value
                pushPrepTask = nil
            }

            ensureRTC()

            do {
                try await ensureSignalingForCall(callId: callId, userId: userId)
            } catch {
                callFailedReason = "Step 3: Signaling connect failed (server unreachable?)"
                throw error
            }

            rtc?.activateAudioSession()

            do {
                try await sendAcceptWithRetry(callId: callId, userId: userId, maxAttempts: 5)
            } catch {
                callFailedReason = "Step 4: \(error.localizedDescription)"
                throw error
            }

            startConnectTimeout(seconds: 30)
            startAcceptMonitor(callId: callId, userId: userId)

        } catch {
            print("❌ Incoming accept failed: \(error.localizedDescription)")
            if callFailedReason == nil {
                callFailedReason = "Unknown: \(error.localizedDescription)"
            }
            showCallFailedAlert = true
            await endCallInternal(remote: false, sendSignal: false)
        }
    }

    // MARK: - Hangup (lokálny user)

    func hangup() {
        print("🔚 [CallController] hangup() requested")
        if let uuid = activeUUID() {
            callManager.endCall(uuid: uuid)
            // CallKit zavolá onEnd → endCallInternal
        } else {
            Task { await endCallInternal(remote: false, sendSignal: true) }
        }
    }

    // MARK: - Mute / Speaker

    func toggleMute() {
        let newMuted = !isMuted
        isMuted = newMuted
        rtc?.setMicrophoneEnabled(!newMuted)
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
            // Spadlo — ukonči
            Task { await endCallInternal(remote: true, sendSignal: false) }
        case .disconnected:
            // Prechodný stav, WebRTC sa môže pokúsiť reconnect
            // Nerobíme nič, počkáme či sa to vráti na connected alebo failed
            break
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
            break // Už aktívne

        default:
            print("⚠️ [CallController] Cannot go active from \(callState)")
        }
    }

    // MARK: - Signaling room handling

    private func connectSignalingForCall(callId: String, userId: String) async throws {
        // 🔥 Healthcheck pred prepojením — detekuje stale socket
        if signaling.isConnected {
            let healthy = await signaling.ensureHealthy(timeout: 3.0)
            if !healthy {
                print("⚠️ [CallController] Signaling was stale, ensureHealthy did reconnect")
            }
        }

        // Ak sme už v správnom roomu po reconnect-e, hotovo
        if signaling.isConnected && signaling.currentRoomId == callId {
            wireSignalingCallbacks()
            return
        }

        // Inak prepoj do call roomu
        if signaling.isConnected {
            signaling.close()
            await signaling.waitForClose(minDelay: 0.2)
        }

        signaling.connect(roomId: callId, username: userId)

        // 🔥 Retry logika pre cold start (Render free tier môže byť pomalý)
        let joined = await signaling.waitForJoinWithRetry(maxAttempts: 3, perAttemptTimeout: 8.0)
        if !joined {
            print("⚠️ [CallController] Could not join call room after retries")
            throw NSError(domain: "CallController", code: -20, userInfo: [NSLocalizedDescriptionKey: "Cannot reach signaling server"])
        }

        wireSignalingCallbacks()
    }

    private func setupSignalingCallbacks() {
        wireSignalingCallbacks()
    }

    private func wireSignalingCallbacks() {
        // POZOR: onOffer/onAnswer/onCandidate nastavuje WebRTCManager — neprepisuj!

        signaling.onCallAccepted = { [weak self] _ in
            Task { @MainActor in
                await self?.onPeerAccepted()
            }
        }

        signaling.onCallEnded = { [weak self] _ in
            Task { @MainActor in
                await self?.endCallInternal(remote: true, sendSignal: false)
            }
        }
    }

    private func onPeerAccepted() async {
        print("🎉 [CallController] Peer accepted — starting WebRTC offer")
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

    // MARK: - Internal end / cleanup

    private func endCallInternal(remote: Bool, sendSignal: Bool) async {
        print("🔚 [CallController] endCallInternal remote=\(remote), sendSignal=\(sendSignal)")

        cancelConnectTimeout()

        let callId = currentCallId ?? UserDefaults.standard.string(forKey: "activeCallId") ?? ""

        // Send hangup signal pred zatvorením socketu
        if sendSignal && !callId.isEmpty {
            signaling.sendHangup(callId: callId)
        }

        // Notify backend
        if !callId.isEmpty {
            sendEndToBackend(callId: callId)
        }

        // CallKit cleanup ak ešte nebol ended
        if !remote, let uuid = activeUUID() {
            callManager.endCall(uuid: uuid)
        }
        if remote, let uuid = activeUUID() {
            callManager.reportCallEnded(uuid: uuid, reason: .remoteEnded)
        }

        // WebRTC cleanup
        rtc?.leave()
        rtc = nil

        // Audio cleanup
        AudioManager.shared.stopRingback()
        AudioManager.shared.resetAudioSession()

        // Signaling: close call room with delay (let hangup signal flush)
        signaling.close(delaySeconds: 0.5)

        // Reset state
        callState = .ended
        showCallScreen = false
        isMuted = false
        isSpeakerOn = false
        callUUID = nil
        currentCallId = nil

        UserDefaults.standard.removeObject(forKey: "activeCallId")
        UserDefaults.standard.removeObject(forKey: "activeCallUUID")
        UserDefaults.standard.removeObject(forKey: "activeCallPeerId")
        UserDefaults.standard.removeObject(forKey: "otherPartyName")
        UserDefaults.standard.removeObject(forKey: "incomingCallerId")
        UserDefaults.standard.removeObject(forKey: "callStartDate")

        NotificationCenter.default.post(name: .init("RefreshBalance"), object: nil)

        // Po krátkej pauze sa vráť na chat room (ak sme prihlásení)
        // Po krátkej pauze sa vráť na chat room
        try? await Task.sleep(nanoseconds: 1_500_000_000)  // 🔥 Vyšší delay pre stabilitu

        // 🔥 Guard: ak medzitým začal nový hovor, neprerušuj jeho signaling
        switch callState {
        case .idle, .ended:
            if let userId = currentUserId {
                signaling.connect(roomId: "chat", username: userId)
            }
        default:
            print("⏭️ [CallController] New call started during cleanup, skipping chat reconnect")
            return
        }

        // Po sekunde resetuj na idle
        try? await Task.sleep(nanoseconds: 300_000_000)
        if case .ended = callState {
            callState = .idle
        }
    }

    private func forceEndCallKit() {
        if let uuid = activeUUID() {
            callManager.endCall(uuid: uuid)
        }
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
                    self.callFailedReason = "Step 5: Timeout — accept sent but no offer received in \(seconds)s"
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
        if let s = UserDefaults.standard.string(forKey: "activeCallUUID"),
           let u = UUID(uuidString: s) { return u }
        return nil
    }

    private func requestCallStart(callerId: String, callerName: String, calleeId: String) async throws -> String {
        guard let url = URL(string: "\(apiBase).call.start") else {
            throw NSError(domain: "CallController", code: -1)
        }
        guard let session = Clerk.shared.session,
              let token = try? await session.getToken() else {
            throw NSError(domain: "CallController", code: -2)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token.jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "callerId": callerId,
            "callerName": callerName,
            "advisorId": calleeId
        ])

        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = json["message"] as? [String: Any] else {
            throw NSError(domain: "CallController", code: -3)
        }
        if let success = msg["success"] as? Bool, !success {
            throw NSError(domain: "CallController", code: -4, userInfo: [NSLocalizedDescriptionKey: "Call rejected by server"])
        }
        guard let callId = msg["callId"] as? String else {
            throw NSError(domain: "CallController", code: -5)
        }
        return callId
    }

    private func sendEndToBackend(callId: String) {
        Task {
            guard let url = URL(string: "\(apiBase).call.end"),
                  let session = Clerk.shared.session,
                  let token = try? await session.getToken() else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token.jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["callId": callId])
            _ = try? await URLSession.shared.data(for: req)
        }
    }
}
// MARK: - Push notification handling

extension CallController {
    /// Volá sa z PushRegistryManager keď príde VoIP push.
    /// Bootstrapne controller ak treba (cold start) a pred-pripojí signaling.
    func prepareForIncomingPush(callId: String, callerName: String, callerId: String) {
        // Cold start: ak Clerk ešte nie je loaded, použijeme uložené credentials
        bootstrapFromPersistedIfNeeded()

        guard let userId = UserDefaults.standard.string(forKey: "currentUserId") else {
            print("⚠️ [CallController] No persisted userId — cannot pre-connect signaling")
            return
        }

        // Ulož metadata pre neskorší accept
        UserDefaults.standard.set(callId, forKey: "activeCallId")
        UserDefaults.standard.set(callerName, forKey: "otherPartyName")
        UserDefaults.standard.set(callerId, forKey: "incomingCallerId")

        // Pre-connect signaling asynchrónne
        // 🔥 Ulož Task do pushPrepTask aby na ňu mohol počkať handleIncomingAccepted
        pushPrepTask = Task {
            let signaling = SignalingClient.shared
            if signaling.isConnected {
                signaling.close()
                await signaling.waitForClose(minDelay: 0.3)
            }
            signaling.connect(roomId: callId, username: userId)
            let joined = await signaling.waitForJoinWithRetry(maxAttempts: 2, perAttemptTimeout: 8.0)
            print(joined
                  ? "✅ [CallController] Pre-connected signaling for incoming push"
                  : "⚠️ [CallController] Pre-connect timed out, accept will retry")
        }
    }
}
