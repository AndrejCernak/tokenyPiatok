import Foundation
import UIKit

extension Notification.Name {
    static let chatMessageReceived = Notification.Name("chatMessageReceived")
    static let signalingJoined = Notification.Name("SignalingJoined")
}

/// Jediný, sám sa spravujúci WebSocket k signaling serveru.
///
/// Princíp:
/// - Socket je trvalý. Keď spadne (Render cold-start, sieť, background), sám sa
///   znovu pripojí do `targetRoom`.
/// - V pokoji je socket v "idle" miestnosti = `username` (chat sa routuje podľa
///   username globálne, takže miestnosť pri chate nehrá rolu).
/// - Počas hovoru sa socket prepne do miestnosti `callId` (cez `enterCallRoom`)
///   a po hovore späť do idle miestnosti (`leaveCallRoom`). Signály hovoru sa
///   routujú podľa miestnosti, preto je dedikovaná miestnosť na hovor nutná.
///
/// Viac hovorov naraz v systéme funguje automaticky: každý pár má vlastné
/// `callId` = vlastnú miestnosť. Jedno zariadenie je vždy len v jednom hovore.
final class SignalingClient {

    static let shared = SignalingClient(
        url: URL(string: "wss://signalingserver-f98f.onrender.com/ws")!
    )

    private let url: URL

    // MARK: - Stav (mutovaný len na `queue`)
    private let queue = DispatchQueue(label: "SignalingClient.state")
    private var socket: URLSessionWebSocketTask?
    private var username: String?
    private var targetRoom: String?
    private var generation = 0
    private var joined = false
    private var reconnectAttempts = 0

    // MARK: - Heartbeat
    private var pingTimer: Timer?
    private var lastPong = Date()
    private let pingInterval: TimeInterval = 25
    private let pongTimeout: TimeInterval = 60

    private var idleRoom: String { username ?? "chat" }

    var isConnected: Bool {
        queue.sync { socket?.state == .running && joined }
    }

    var currentRoomId: String? {
        queue.sync { targetRoom }
    }

    // MARK: - Callbacks (volá sa z receive vlákna)
    var onIncomingCall: ((_ callerId: String, _ callId: String) -> Void)?
    var onCallAccepted: ((_ callId: String) -> Void)?
    var onCallEnded: ((_ callId: String) -> Void)?
    var onPeerLeft: ((_ peerId: String) -> Void)?
    var onOffer: ((_ sdp: String) -> Void)?
    var onAnswer: ((_ sdp: String) -> Void)?
    var onCandidate: ((_ candidate: String, _ sdpMLineIndex: Int, _ sdpMid: String?) -> Void)?

    private var lastAcceptedCallId: String?

    init(url: URL) {
        self.url = url
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil
        )
    }

    @objc private func appWillEnterForeground() {
        queue.async {
            guard self.username != nil else { return }
            if self.socket?.state != .running {
                self.openSocket(room: self.targetRoom ?? self.idleRoom)
            }
        }
    }

    // MARK: - Public API

    /// Spustí trvalý socket pre daného používateľa (idle miestnosť = userId).
    /// Idempotentné.
    func start(username: String) {
        queue.async {
            self.username = username
            let idle = username
            // Ak prebieha hovor (targetRoom je callId), nechaj ho — len zaisti živý socket.
            if let t = self.targetRoom, t != idle {
                if self.socket?.state != .running { self.openSocket(room: t) }
                return
            }
            self.targetRoom = idle
            if self.socket?.state == .running && self.joined { return }
            self.openSocket(room: idle)
        }
    }

    /// Prepne socket do hovorovej miestnosti a počká, kým server potvrdí join.
    @discardableResult
    func enterCallRoom(callId: String) async -> Bool {
        queue.async {
            self.targetRoom = callId
            self.openSocket(room: callId)
        }
        return await waitForJoin(room: callId, timeout: 10)
    }

    /// Vráti socket späť do idle miestnosti po skončení hovoru.
    func leaveCallRoom() {
        queue.async {
            self.targetRoom = self.idleRoom
            self.openSocket(room: self.idleRoom)
        }
    }

    // MARK: - Socket lifecycle (vždy na `queue`)

    private func openSocket(room: String) {
        generation += 1
        let gen = generation
        joined = false

        socket?.cancel(with: .goingAway, reason: nil)

        let task = URLSession(configuration: .default).webSocketTask(with: url)
        socket = task
        task.resume()

        guard let user = username else { return }
        // Join sa zaradí do fronty socketu a odošle po nadviazaní spojenia.
        sendRaw(["type": "join", "roomId": room, "username": user])
        receive(gen: gen)
        print("🔗 [Signaling] Opening room=\(room) user=\(user) gen=\(gen)")
    }

    private func receive(gen: Int) {
        socket?.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation else { return } // zastaralý socket
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text): self.handleMessage(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) { self.handleMessage(text) }
                    @unknown default: break
                    }
                    self.receive(gen: gen) // re-arm
                case .failure(let error):
                    print("❌ [Signaling] Receive error: \(error.localizedDescription)")
                    self.scheduleReconnect(gen: gen)
                }
            }
        }
    }

    private func scheduleReconnect(gen: Int) {
        guard gen == generation else { return }
        stopPingTimer()
        joined = false
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil

        reconnectAttempts += 1
        let delay = min(pow(2.0, Double(min(reconnectAttempts, 4))) * 0.25, 5.0)
        let room = targetRoom ?? idleRoom
        print("🔄 [Signaling] Reconnecting to \(room) in \(String(format: "%.1f", delay))s (attempt \(reconnectAttempts))")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.username != nil else { return }
            self.openSocket(room: room)
        }
    }

    // MARK: - Heartbeat

    private func startPingTimer() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pingTimer?.invalidate()
            self.lastPong = Date()
            self.pingTimer = Timer.scheduledTimer(withTimeInterval: self.pingInterval, repeats: true) { [weak self] _ in
                self?.queue.async { self?.tick() }
            }
        }
    }

    private func stopPingTimer() {
        DispatchQueue.main.async { [weak self] in
            self?.pingTimer?.invalidate()
            self?.pingTimer = nil
        }
    }

    private func tick() {
        if Date().timeIntervalSince(lastPong) > pongTimeout {
            print("💀 [Signaling] No pong — forcing reconnect")
            scheduleReconnect(gen: generation)
            return
        }
        sendRaw(["type": "ping", "timestamp": Date().timeIntervalSince1970])
    }

    private func waitForJoin(room: String, timeout: TimeInterval) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            let ok = queue.sync { self.joined && self.targetRoom == room }
            if ok { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return queue.sync { self.joined && self.targetRoom == room }
    }

    // MARK: - Senders

    private func sendRaw(_ json: [String: Any]) {
        guard let socket else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let str = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(str)) { error in
            if let error { print("❌ [Signaling] Send error: \(error.localizedDescription)") }
        }
    }

    private func send(_ json: [String: Any]) {
        queue.async { self.sendRaw(json) }
    }

    func sendChatMessage(to: String, content: String, messageId: String, kind: String = "text", filename: String? = nil) {
        var msg: [String: Any] = ["type": "chat-message", "to": to, "content": content, "kind": kind, "messageId": messageId]
        if let filename { msg["filename"] = filename }
        send(msg)
    }

    func sendChatAck(messageId: String) {
        send(["type": "chat-ack", "messageId": messageId])
    }

    func sendChatEdit(to: String, messageId: String, newContent: String) {
        send(["type": "chat-edit", "to": to, "messageId": messageId, "content": newContent])
    }

    func sendChatDelete(to: String, messageId: String) {
        send(["type": "chat-delete", "to": to, "messageId": messageId])
    }

    func sendChatReaction(to: String, messageId: String, emoji: String?) {
        var msg: [String: Any] = ["type": "chat-reaction", "to": to, "messageId": messageId]
        if let emoji { msg["emoji"] = emoji }
        send(msg)
    }

    func sendOffer(sdp: String, callId: String) {
        send(["type": "offer", "sdp": sdp, "callId": callId])
    }

    func sendAnswer(sdp: String, callId: String) {
        send(["type": "answer", "sdp": sdp, "callId": callId])
    }

    func sendCandidate(candidate: String, sdpMLineIndex: Int, sdpMid: String?, callId: String) {
        var msg: [String: Any] = ["type": "candidate", "candidate": candidate, "sdpMLineIndex": sdpMLineIndex, "callId": callId]
        if let mid = sdpMid { msg["sdpMid"] = mid }
        send(msg)
    }

    func sendCall(callId: String, callerName: String) {
        send(["type": "call", "callId": callId, "callerName": callerName])
    }

    func sendAccept(callId: String) {
        send(["type": "accept", "callId": callId])
    }

    func sendHangup(callId: String) {
        send(["type": "hangup", "callId": callId])
    }

    func notifyLocalHangup() {
        guard let callId = UserDefaults.standard.string(forKey: "activeCallId") else { return }
        sendHangup(callId: callId)
    }

    // MARK: - Incoming messages

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "offer":
            if let sdp = json["sdp"] as? String { onOffer?(sdp) }

        case "answer":
            if let sdp = json["sdp"] as? String { onAnswer?(sdp) }

        case "candidate":
            if let cand = json["candidate"] as? String, let mLine = json["sdpMLineIndex"] as? Int {
                onCandidate?(cand, mLine, json["sdpMid"] as? String)
            }

        case "incoming-call":
            let callerId = (json["from"] as? String) ?? "Unknown"
            let callId = json["callId"] as? String ?? ""
            onIncomingCall?(callerId, callId)

        case "call-accepted":
            if let callId = json["callId"] as? String, lastAcceptedCallId != callId {
                lastAcceptedCallId = callId
                onCallAccepted?(callId)
            }

        case "call-ended", "hangup":
            if let callId = json["callId"] as? String {
                let active = UserDefaults.standard.string(forKey: "activeCallId")
                if active == nil || active == callId { onCallEnded?(callId) }
            }

        case "peer-left":
            if let id = json["peerId"] as? String { onPeerLeft?(id) }

        case "joined":
            joined = true
            reconnectAttempts = 0
            lastPong = Date()
            lastAcceptedCallId = nil
            startPingTimer()
            print("✅ [Signaling] Joined room=\(targetRoom ?? "nil")")
            DispatchQueue.main.async { NotificationCenter.default.post(name: .signalingJoined, object: nil) }

        case "pong":
            lastPong = Date()

        case "chat-message":
            handleChatMessage(json)

        case "chat-edit":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String,
                  let content = json["content"] as? String else { return }
            postChat("chatMessageEdited", ["messageId": messageId, "from": from, "to": json["to"] as? String ?? "", "content": content])

        case "chat-delete":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String else { return }
            postChat("chatMessageDeleted", ["messageId": messageId, "from": from, "to": json["to"] as? String ?? ""])

        case "chat-reaction":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String else { return }
            postChat("chatMessageReaction", ["messageId": messageId, "from": from, "to": json["to"] as? String ?? "", "emoji": json["emoji"] as? String ?? ""])

        default:
            break
        }
    }

    private func handleChatMessage(_ json: [String: Any]) {
        guard let messageId = json["messageId"] as? String,
              let from = json["from"] as? String,
              let to = json["to"] as? String,
              let content = json["content"] as? String else { return }

        let kind = ChatMessageKind(rawValue: json["kind"] as? String ?? "text") ?? .text
        let filename = json["filename"] as? String
        let ts = (json["timestamp"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
        let myId = username ?? ""

        let msg = ChatMessage(id: messageId, from: from, to: to, content: content,
                              timestamp: ts, isMine: from == myId, kind: kind, filename: filename)

        sendChatAck(messageId: messageId)

        let ids = [from, to].sorted()
        LocalChatStore.shared.append(msg, conversationId: "chat-\(ids[0])-\(ids[1])")

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .chatMessageReceived, object: msg)
        }
    }

    private func postChat(_ name: String, _ userInfo: [String: Any]) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: NSNotification.Name(name), object: nil, userInfo: userInfo)
        }
    }
}
