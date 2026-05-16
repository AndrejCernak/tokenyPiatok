import Foundation
import UIKit

extension Notification.Name {
    static let chatMessageReceived = Notification.Name("chatMessageReceived")
    static let signalingJoined = Notification.Name("SignalingJoined")
}

final class SignalingClient {

    static let shared = SignalingClient(
        url: URL(string: "wss://signalingserver-f98f.onrender.com/ws")!
    )

    private let url: URL
    private var socket: URLSessionWebSocketTask?
    private var roomId: String?
    private var username: String?

    var isConnected: Bool {
        return socket != nil && socket?.state == .running
    }

    /// Public getter pre CallController
    var currentRoomId: String? { roomId }

    private var savedRoomId: String?
    private var savedUsername: String?
    private var listening = false
    private var lastAcceptedCallId: String? = nil
    private var didJoinRoom: Bool = false
    private var firstReceiveTimestamp: Date? = nil
    private var lastCloseAt: Date? = nil

    // 🔥 NEW: Heartbeat
    private var pingTimer: Timer?
    private var lastPongReceived: Date?
    private let pingInterval: TimeInterval = 25.0
    private let pongTimeout: TimeInterval = 10.0

    private var isInCallRoom: Bool {
        return roomId == UserDefaults.standard.string(forKey: "activeCallId")
    }

    // MARK: Callbacks
    var onIncomingCall: ((_ callerId: String, _ callId: String) -> Void)?
    var onCallAccepted: ((_ callId: String) -> Void)?
    var onCallEnded: ((_ callId: String) -> Void)?
    var onPeerLeft: ((_ peerId: String) -> Void)?
    var onOffer: ((_ sdp: String) -> Void)?
    var onAnswer: ((_ sdp: String) -> Void)?
    var onCandidate: ((_ candidate: String, _ sdpMLineIndex: Int, _ sdpMid: String?) -> Void)?

    init(url: URL) {
        self.url = url
        setupLifecycleObservers()
    }

    private func setupLifecycleObservers() {
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    @objc private func appDidEnterBackground() {
        if isInCallRoom {
            print("🛡️ [SignalingClient] Preserving call room in background")
        } else {
            close()
        }
    }

    @objc private func appWillEnterForeground() {
        if let r = savedRoomId, let u = savedUsername {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.connect(roomId: r, username: u)
            }
        }
    }

    // MARK: - Connect

    func connect(roomId: String, username: String, allowReconnect: Bool = true) {
        self.savedRoomId = roomId
        self.savedUsername = username

        if let socket = socket, socket.state == .running {
            if self.roomId == roomId {
                print("🔗 [SignalingClient] Already in room \(roomId)")
                return
            }
            if !allowReconnect {
                self.username = self.username ?? username
                return
            }
            close()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.performConnect(roomId: roomId, username: username)
            }
            return
        }

        performConnect(roomId: roomId, username: username)
    }

    private func performConnect(roomId: String, username: String) {
        self.roomId = roomId
        self.username = username
        didJoinRoom = false
        firstReceiveTimestamp = nil

        print("🔗 [SignalingClient] Connect to room=\(roomId), user=\(username)")

        let task = URLSession(configuration: .default).webSocketTask(with: url)
        self.socket = task
        task.resume()

        listening = false
        listen()

        // Pošli join s krátkym delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let socket = self.socket, socket.state == .running else {
                // Skús neskôr
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.sendJoinMessage(roomId: roomId, username: username)
                }
                return
            }
            self.sendJoinMessage(roomId: roomId, username: username)
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .signalingJoined, object: nil)
        }
    }

    private func sendJoinMessage(roomId: String, username: String) {
        send(json: ["type": "join", "roomId": roomId, "username": username])
        print("📨 [SignalingClient] Sent join")
    }

    // MARK: - 🔥 Heartbeat

    private func startPingTimer() {
        stopPingTimer()
        lastPongReceived = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pingTimer = Timer.scheduledTimer(withTimeInterval: self.pingInterval, repeats: true) { [weak self] _ in
                self?.tick()
            }
        }
        print("💓 [SignalingClient] Ping timer started")
    }

    private func stopPingTimer() {
        pingTimer?.invalidate()
        pingTimer = nil
    }

    private func tick() {
        // Pošli ping
        sendPing()

        // Skontroluj či pong nepríde príliš dlho
        if let lastPong = lastPongReceived {
            let elapsed = Date().timeIntervalSince(lastPong)
            if elapsed > (pingInterval + pongTimeout) {
                print("💀 [SignalingClient] No pong in \(Int(elapsed))s — socket dead, reconnecting")
                Task { @MainActor in
                    await self.handleStaleSocket()
                }
            }
        }
    }

    private func sendPing() {
        let timestamp = Date().timeIntervalSince1970
        send(json: ["type": "ping", "timestamp": timestamp])
    }

    private func handleStaleSocket() async {
        // Close stale socket
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        didJoinRoom = false
        stopPingTimer()

        guard let r = savedRoomId, let u = savedUsername else { return }
        print("🔄 [SignalingClient] Auto-reconnecting after stale detection")
        await waitForClose(minDelay: 0.3)
        performConnect(roomId: r, username: u)
    }

    /// Aktívna kontrola — pošle ping a počká na pong
    func ensureHealthy(timeout: TimeInterval = 3.0) async -> Bool {
        guard isConnected else {
            // Pokús sa reconnect
            return await reconnectIfPossible()
        }

        let beforePong = lastPongReceived
        sendPing()

        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if let lastPong = lastPongReceived, lastPong != beforePong {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        // Pong nestihol — reconnect
        print("⚠️ [SignalingClient] Healthcheck failed — pong timeout")
        return await reconnectIfPossible()
    }

    private func reconnectIfPossible() async -> Bool {
        guard let r = savedRoomId, let u = savedUsername else { return false }

        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        didJoinRoom = false
        stopPingTimer()

        await waitForClose(minDelay: 0.3)
        performConnect(roomId: r, username: u)

        // Pre cold start dáme generóznejší timeout
        return await waitForJoinWithRetry(maxAttempts: 2, perAttemptTimeout: 10.0)
    }

    /// Robustnejšia varianta waitForJoin pre cold start scenáre
    func waitForJoinWithRetry(maxAttempts: Int = 3, perAttemptTimeout: TimeInterval = 8.0) async -> Bool {
        for attempt in 1...maxAttempts {
            print("⏳ [SignalingClient] Join attempt \(attempt)/\(maxAttempts) (timeout \(Int(perAttemptTimeout))s)")
            let joined = await waitForJoin(timeout: perAttemptTimeout)
            if joined { return true }

            if attempt < maxAttempts {
                guard let r = savedRoomId, let u = savedUsername else { return false }
                print("🔄 [SignalingClient] Reconnecting for retry...")
                socket?.cancel(with: .goingAway, reason: nil)
                socket = nil
                didJoinRoom = false
                stopPingTimer()
                await waitForClose(minDelay: 0.5)
                performConnect(roomId: r, username: u)
            }
        }
        return false
    }

    // MARK: - Chat

    func sendChatMessage(to: String, content: String, messageId: String, kind: String = "text", filename: String? = nil) {
        var msg: [String: Any] = [
            "type": "chat-message",
            "to": to,
            "content": content,
            "kind": kind,
            "messageId": messageId
        ]
        if let filename { msg["filename"] = filename }
        send(json: msg)
    }

    func sendChatAck(messageId: String) {
        send(json: ["type": "chat-ack", "messageId": messageId])
    }

    func sendChatEdit(to: String, messageId: String, newContent: String) {
        send(json: ["type": "chat-edit", "to": to, "messageId": messageId, "content": newContent])
    }

    func sendChatDelete(to: String, messageId: String) {
        send(json: ["type": "chat-delete", "to": to, "messageId": messageId])
    }

    func sendChatReaction(to: String, messageId: String, emoji: String?) {
        var msg: [String: Any] = ["type": "chat-reaction", "to": to, "messageId": messageId]
        if let emoji = emoji { msg["emoji"] = emoji }
        send(json: msg)
    }

    // MARK: - Close

    func close(delaySeconds: TimeInterval = 0) {
        if delaySeconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
                self?.performClose()
            }
        } else {
            performClose()
        }
    }

    private func performClose() {
        stopPingTimer()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        roomId = nil
        lastAcceptedCallId = nil
        didJoinRoom = false
        lastCloseAt = Date()
    }

    // MARK: - WebRTC senders

    func sendOffer(sdp: String, callId: String) {
        send(json: ["type": "offer", "sdp": sdp, "callId": callId])
    }

    func sendAnswer(sdp: String, callId: String) {
        send(json: ["type": "answer", "sdp": sdp, "callId": callId])
    }

    func sendCandidate(candidate: String, sdpMLineIndex: Int, sdpMid: String?, callId: String) {
        var msg: [String: Any] = [
            "type": "candidate",
            "candidate": candidate,
            "sdpMLineIndex": sdpMLineIndex,
            "callId": callId
        ]
        if let mid = sdpMid { msg["sdpMid"] = mid }
        send(json: msg)
    }

    func sendCall(callId: String, callerName: String) {
        send(json: ["type": "call", "callId": callId, "callerName": callerName])
    }

    func sendAccept(callId: String) {
        send(json: ["type": "accept", "callId": callId])
    }

    func sendHangup(callId: String) {
        send(json: ["type": "hangup", "callId": callId])
    }

    func notifyLocalHangup() {
        guard let callId = UserDefaults.standard.string(forKey: "activeCallId") else { return }
        sendHangup(callId: callId)
    }

    // MARK: - Internals

    private func listen() {
        if listening { return }
        listening = true
        if firstReceiveTimestamp == nil { firstReceiveTimestamp = Date() }

        socket?.receive { [weak self] result in
            guard let self else { return }

            switch result {
            case .failure(let error):
                print("❌ [SignalingClient] Receive error: \(error.localizedDescription)")
                self.listening = false
                return

            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleMessage(text)
                    }
                @unknown default:
                    break
                }
            }

            self.listening = false
            self.listen()
        }
    }

    private func send(json: [String: Any]) {
        guard let socket else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: json)
            let str = String(data: data, encoding: .utf8)!
            socket.send(.string(str)) { error in
                if let error {
                    print("❌ [SignalingClient] Send error: \(error.localizedDescription)")
                }
            }
        } catch {
            print("❌ [SignalingClient] JSON encode error: \(error.localizedDescription)")
        }
    }

    private func handleMessage(_ text: String) {
        guard
            let data = text.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = json["type"] as? String
        else { return }

        switch type {

        case "offer":
            if let sdp = json["sdp"] as? String { onOffer?(sdp) }

        case "answer":
            if let sdp = json["sdp"] as? String { onAnswer?(sdp) }

        case "candidate":
            if let cand = json["candidate"] as? String,
               let mLine = json["sdpMLineIndex"] as? Int {
                let mid = json["sdpMid"] as? String
                onCandidate?(cand, mLine, mid)
            }

        case "incoming-call":
            let callerId = (json["from"] as? String) ?? "Unknown"
            let callId = json["callId"] as? String ?? ""
            onIncomingCall?(callerId, callId)

        case "call-accepted":
            if let callId = json["callId"] as? String {
                if self.lastAcceptedCallId != callId {
                    self.lastAcceptedCallId = callId
                    onCallAccepted?(callId)
                }
            }

        case "call-ended", "hangup":
            if let callId = json["callId"] as? String {
                let active = UserDefaults.standard.string(forKey: "activeCallId")
                if active == nil || active == callId {
                    onCallEnded?(callId)
                }
            }

        case "peer-left":
            if let id = json["peerId"] as? String { onPeerLeft?(id) }

        case "joined":
            didJoinRoom = true
            lastPongReceived = Date()
            startPingTimer() // 🔥 Spustí heartbeat keď sme v roomu
            print("✅ [SignalingClient] Joined room=\(roomId ?? "nil")")

        // 🔥 NEW: Pong response
        case "pong":
            lastPongReceived = Date()

        case "chat-message":
            guard
                let messageId = json["messageId"] as? String,
                let from = json["from"] as? String,
                let to = json["to"] as? String,
                let content = json["content"] as? String
            else { return }

            let kindRaw = json["kind"] as? String ?? "text"
            let kind = ChatMessageKind(rawValue: kindRaw) ?? .text
            let filename = json["filename"] as? String
            let tsString = json["timestamp"] as? String
            let ts = tsString.flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()

            let myId = self.username ?? ""

            let msg = ChatMessage(
                id: messageId, from: from, to: to, content: content,
                timestamp: ts, isMine: from == myId, kind: kind, filename: filename
            )

            sendChatAck(messageId: messageId)

            let ids = [from, to].sorted()
            let conversationId = "chat-\(ids[0])-\(ids[1])"
            LocalChatStore.shared.append(msg, conversationId: conversationId)

            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .chatMessageReceived, object: msg)
            }

        case "chat-edit":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String,
                  let content = json["content"] as? String else { return }
            let to = json["to"] as? String
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("chatMessageEdited"),
                    object: nil,
                    userInfo: ["messageId": messageId, "from": from, "to": to ?? "", "content": content]
                )
            }

        case "chat-delete":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String else { return }
            let to = json["to"] as? String
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("chatMessageDeleted"),
                    object: nil,
                    userInfo: ["messageId": messageId, "from": from, "to": to ?? ""]
                )
            }

        case "chat-reaction":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String else { return }
            let to = json["to"] as? String
            let emoji = json["emoji"] as? String
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("chatMessageReaction"),
                    object: nil,
                    userInfo: ["messageId": messageId, "from": from, "to": to ?? "", "emoji": emoji ?? ""]
                )
            }

        default:
            break
        }
    }

    func waitForJoin(timeout: TimeInterval = 1.0) async -> Bool {
        if didJoinRoom { return true }

        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if didJoinRoom {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return didJoinRoom
    }

    func waitForClose(minDelay: TimeInterval = 0.2) async {
        let now = Date()
        let since = lastCloseAt.map { now.timeIntervalSince($0) } ?? .infinity
        if since >= minDelay { return }
        let remain = minDelay - since
        try? await Task.sleep(nanoseconds: UInt64(remain * 1_000_000_000))
    }
}
