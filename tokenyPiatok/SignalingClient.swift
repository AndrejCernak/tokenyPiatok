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

    static let shared = SignalingClient(url: AppConfig.signalingURL)

    private let url: URL
    /// Jedna zdieľaná session. Predtým sa pri KAŽDOM pripojení vytvárala nová
    /// a nikdy sa nezrušila — po viacerých hovoroch/reconnectoch to viedlo
    /// k únikom a náhodne zlyhávajúcemu pripojeniu do hovorovej miestnosti.
    private let session = URLSession(configuration: .default)

    // MARK: - Stav (mutovaný len na `queue`)
    private let queue = DispatchQueue(label: "SignalingClient.state")
    private var socket: URLSessionWebSocketTask?
    private var username: String?
    private var targetRoom: String?
    private var generation = 0
    private var joined = false
    private var reconnectAttempts = 0
    /// Kedy sme naposledy otvorili spojenie. Bráni tomu, aby sa počas
    /// nadväzovania spojenia otvorilo ďalšie (a server ich striedavo zabíjal).
    private var socketOpenedAt = Date.distantPast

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
    /// Niekto prijal hovor. `from` = kto (v konferencii prijíma viac ľudí).
    var onCallAccepted: ((_ from: String, _ callId: String) -> Void)?
    var onCallEnded: ((_ callId: String) -> Void)?
    var onPeerLeft: ((_ peerId: String) -> Void)?
    /// Niekto sa pripojil do hovorovej miestnosti (pre-connect pri zvonení alebo accept).
    var onPeerJoined: ((_ peerId: String) -> Void)?
    /// SDP/ICE signály — `from` určuje, s ktorým účastníkom sa spájame (mesh).
    var onOffer: ((_ from: String, _ sdp: String) -> Void)?
    var onAnswer: ((_ from: String, _ sdp: String) -> Void)?
    var onCandidate: ((_ from: String, _ candidate: String, _ sdpMLineIndex: Int, _ sdpMid: String?) -> Void)?
    /// Prizvaný práve telefonuje inde.
    var onPeerBusy: ((_ from: String) -> Void)?
    /// Meno / mute stav účastníka konferencie.
    var onConfState: ((_ from: String, _ name: String?, _ muted: Bool?) -> Void)?
    /// Miestnosť je plná (max 5 účastníkov).
    var onRoomFull: (() -> Void)?
    /// Skupina sa zmenila (premenovanie, pridanie člena, odchod) — treba obnoviť stav.
    var onGroupChanged: ((_ groupId: String) -> Void)?

    /// ŽIVÉ zloženie miestnosti (bez seba). Aktualizuje sa z `joined`, `peer-joined`
    /// a `peer-left` — je to jediný spoľahlivý zdroj pravdy o tom, kto je v hovore.
    /// Predtým sa používal len snímok z okamihu pripojenia, takže účastníci, ktorí
    /// pribudli neskôr, v zozname navždy chýbali.
    private var roomPeers: Set<String> = []
    private var lastJoinWasRoomFull = false

    var currentRoomPeers: [String] {
        queue.sync { Array(roomPeers) }
    }

    /// Posledný pokus o vstup do miestnosti zlyhal preto, že bola plná.
    var lastJoinRejectedAsFull: Bool {
        queue.sync { lastJoinWasRoomFull }
    }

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
            if self.socket?.state == .running {
                if self.joined { return }
                // Join práve letí — nepretŕhaj ho ďalším spojením.
                if Date().timeIntervalSince(self.socketOpenedAt) < 10 { return }
            }
            self.openSocket(room: idle)
        }
    }

    /// Prepne socket do hovorovej miestnosti a počká, kým server potvrdí join.
    /// Vráti zoznam účastníkov, ktorí už v miestnosti sú (nim posielame offer),
    /// alebo nil pri zlyhaní / plnej miestnosti.
    @discardableResult
    func enterCallRoom(callId: String) async -> [String]? {
        // Už sme v tejto miestnosti (pre-connect počas zvonenia) → NEotváraj socket
        // znova. Re-join by na serveri na okamih vyprázdnil miestnosť a volajúcemu
        // by mohol uletieť falošný call-ended (race, ktorý náhodne zabíjal accept).
        let alreadyIn = queue.sync {
            joined && targetRoom == callId && socket?.state == .running
        }
        if alreadyIn {
            let peers = queue.sync { Array(roomPeers) }
            AppLog.info("SIG-ROOM-READY", ["call": callId, "peers": peers.joined(separator: ",")])
            return peers
        }

        queue.async { self.switchRoom(to: callId) }

        if await waitForJoin(room: callId, timeout: 8) {
            let peers = queue.sync { Array(roomPeers) }
            AppLog.ok("SIG-JOINED", ["call": callId, "peers": peers.joined(separator: ",")])
            return peers
        }
        if queue.sync(execute: { self.lastJoinWasRoomFull }) {
            AppLog.error("SIG-ROOM-FULL", ["call": callId])
            return nil
        }

        // Socket vyzeral živý, ale server na join neodpovedal („ticho mŕtve"
        // spojenie po uspatí appky). Postav ho odznova, nech hovor nepadne
        // len kvôli tomu.
        AppLog.warn("SIG-JOIN-RETRY", ["call": callId, "dovod": "server neodpovedal do 8 s"])
        queue.async { self.openSocket(room: callId) }
        guard await waitForJoin(room: callId, timeout: 10) else {
            AppLog.error("SIG-JOIN-FAIL", ["call": callId, "dovod": "nepodarilo sa vstúpiť do miestnosti hovoru"])
            return nil
        }
        let peers = queue.sync { Array(roomPeers) }
        AppLog.ok("SIG-JOINED", ["call": callId, "peers": peers.joined(separator: ","), "poznamka": "po obnove spojenia"])
        return peers
    }

    /// Vráti socket späť do idle miestnosti po skončení hovoru.
    func leaveCallRoom() {
        queue.async { self.switchRoom(to: self.idleRoom) }
    }

    /// Zmena miestnosti. Keď spojenie žije, pošle sa doň len nový `join`.
    /// Otvorenie NOVÉHO spojenia server na okamih vyhodnotil ako odchod
    /// z hovoru — druhej strane prestalo zvoniť a hovor sa už nespojil.
    private func switchRoom(to room: String) {
        targetRoom = room
        lastJoinWasRoomFull = false

        guard socket?.state == .running, joined else {
            openSocket(room: room)
            return
        }
        joined = false
        roomPeers.removeAll()
        socketOpenedAt = Date()
        sendJoin(room: room)
        AppLog.info("SIG-SWITCH", ["room": room, "sposob": "existujuce spojenie"])
    }

    // MARK: - Socket lifecycle (vždy na `queue`)

    private func openSocket(room: String) {
        generation += 1
        let gen = generation
        joined = false
        roomPeers.removeAll()
        socketOpenedAt = Date()

        socket?.cancel(with: .goingAway, reason: nil)

        let task = session.webSocketTask(with: url)
        socket = task
        task.resume()

        guard let user = username else { return }
        // Join sa zaradí do fronty socketu a odošle po nadviazaní spojenia.
        sendJoin(room: room)
        receive(gen: gen)
        AppLog.info("SIG-OPEN", ["room": room, "user": user, "gen": gen])
    }

    private func sendJoin(room: String) {
        guard let user = username else { return }
        sendRaw(["type": "join", "roomId": room, "username": user])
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
                    AppLog.warn("SIG-DROP", ["room": self.targetRoom, "chyba": error.localizedDescription])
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
        AppLog.warn("SIG-RECONNECT", ["room": room, "o": String(format: "%.1fs", delay), "pokus": reconnectAttempts])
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
            AppLog.error("SIG-NO-PONG", ["room": targetRoom, "poznamka": "server neodpovedá, obnovujem spojenie"])
            scheduleReconnect(gen: generation)
            return
        }
        sendRaw(["type": "ping", "timestamp": Date().timeIntervalSince1970])
    }

    private func waitForJoin(room: String, timeout: TimeInterval) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if queue.sync(execute: { self.lastJoinWasRoomFull }) { return false }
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

    /// Skupinová správa — server ju doručí každému členovi zvlášť.
    func sendGroupChatMessage(groupId: String, groupName: String, members: [String],
                              content: String, messageId: String,
                              kind: String = "text", filename: String? = nil) {
        var msg: [String: Any] = [
            "type": "chat-message", "members": members, "groupId": groupId,
            "groupName": groupName, "content": content, "kind": kind, "messageId": messageId
        ]
        if let filename { msg["filename"] = filename }
        send(msg)
    }

    /// Oznám členom skupiny, že sa zmenila (názov, členovia).
    func sendGroupChanged(groupId: String, members: [String]) {
        send(["type": "group-changed", "groupId": groupId, "members": members])
    }

    func sendGroupChatEdit(groupId: String, members: [String], messageId: String, newContent: String) {
        send(["type": "chat-edit", "members": members, "groupId": groupId,
              "messageId": messageId, "content": newContent])
    }

    func sendGroupChatDelete(groupId: String, members: [String], messageId: String) {
        send(["type": "chat-delete", "members": members, "groupId": groupId, "messageId": messageId])
    }

    func sendGroupChatReaction(groupId: String, members: [String], messageId: String, emoji: String?) {
        var msg: [String: Any] = ["type": "chat-reaction", "members": members,
                                  "groupId": groupId, "messageId": messageId]
        if let emoji { msg["emoji"] = emoji }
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

    func sendOffer(sdp: String, callId: String, to: String) {
        send(["type": "offer", "sdp": sdp, "callId": callId, "to": to])
    }

    func sendAnswer(sdp: String, callId: String, to: String) {
        send(["type": "answer", "sdp": sdp, "callId": callId, "to": to])
    }

    func sendCandidate(candidate: String, sdpMLineIndex: Int, sdpMid: String?, callId: String, to: String) {
        var msg: [String: Any] = ["type": "candidate", "candidate": candidate, "sdpMLineIndex": sdpMLineIndex, "callId": callId, "to": to]
        if let mid = sdpMid { msg["sdpMid"] = mid }
        send(msg)
    }

    func sendCall(callId: String, callerName: String) {
        send(["type": "call", "callId": callId, "callerName": callerName])
    }

    func sendAccept(callId: String) {
        send(["type": "accept", "callId": callId])
    }

    /// Odchod z hovoru. Server pošle ostatným peer-left; keď ostane posledný
    /// človek, server mu pošle aj call-ended. Tým jeden mechanizmus pokrýva
    /// 1:1 hovory (zavesenie = koniec) aj konferencie (hovor beží ďalej).
    func sendLeaveCall() {
        send(["type": "leave"])
    }

    /// Prizvaný telefonuje inde — pošli prizývajúcemu "obsadené".
    /// Routuje sa globálne cez users mapu, nie cez miestnosť.
    func sendBusy(to: String, callId: String) {
        send(["type": "busy", "to": to, "callId": callId])
    }

    /// Ohlás ostatným v miestnosti svoje meno a mute stav.
    func sendConfState(name: String, muted: Bool) {
        send(["type": "conf-state", "name": name, "muted": muted])
    }

    func notifyLocalHangup() {
        sendLeaveCall()
    }

    // MARK: - Incoming messages

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "offer":
            if let sdp = json["sdp"] as? String, let from = json["from"] as? String {
                onOffer?(from, sdp)
            }

        case "answer":
            if let sdp = json["sdp"] as? String, let from = json["from"] as? String {
                onAnswer?(from, sdp)
            }

        case "candidate":
            if let cand = json["candidate"] as? String, let mLine = json["sdpMLineIndex"] as? Int,
               let from = json["from"] as? String {
                onCandidate?(from, cand, mLine, json["sdpMid"] as? String)
            }

        case "incoming-call":
            let callerId = (json["from"] as? String) ?? "Unknown"
            let callId = json["callId"] as? String ?? ""
            AppLog.info("SIG-INCOMING", ["call": callId, "od": callerId])
            onIncomingCall?(callerId, callId)

        case "call-accepted":
            // V konferencii prijíma viac ľudí — každý accept sa hlási zvlášť.
            if let callId = json["callId"] as? String, let from = json["from"] as? String {
                AppLog.ok("SIG-ACCEPTED", ["call": callId, "prijal": from])
                onCallAccepted?(from, callId)
            }

        case "call-ended", "hangup":
            let callId = json["callId"] as? String ?? ""
            let active = UserDefaults.standard.string(forKey: "activeCallId")
            let mine = active == nil || callId.isEmpty || active == callId
            AppLog.info("SIG-CALL-ENDED", ["call": callId.isEmpty ? active : callId,
                                            "od": json["from"] as? String,
                                            "pouzite": mine ? "ano" : "nie (iny hovor)"])
            if mine { onCallEnded?(callId) }

        case "peer-left":
            if let id = json["peerId"] as? String {
                roomPeers.remove(id)
                onPeerLeft?(id)
            }

        case "peer-joined":
            if let id = json["peerId"] as? String {
                roomPeers.insert(id)
                onPeerJoined?(id)
            }

        case "peer-busy":
            if let from = json["from"] as? String { onPeerBusy?(from) }

        case "conf-state":
            if let from = json["from"] as? String {
                onConfState?(from, json["name"] as? String, json["muted"] as? Bool)
            }

        case "group-changed":
            if let gid = json["groupId"] as? String { onGroupChanged?(gid) }

        case "room-full":
            lastJoinWasRoomFull = true
            onRoomFull?()

        case "joined":
            joined = true
            reconnectAttempts = 0
            lastPong = Date()
            roomPeers = Set((json["peers"] as? [String]) ?? [])
            startPingTimer()
            AppLog.ok("SIG-JOIN-OK", ["room": targetRoom, "peers": roomPeers.sorted().joined(separator: ",")])
            DispatchQueue.main.async { NotificationCenter.default.post(name: .signalingJoined, object: nil) }

        case "pong":
            lastPong = Date()

        case "chat-message":
            handleChatMessage(json)

        case "chat-edit":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String,
                  let content = json["content"] as? String else { return }
            let to = json["to"] as? String ?? username ?? ""
            let gid = json["groupId"] as? String
            // Zapíš do lokálnej histórie VŽDY (aj keď chat práve nie je otvorený)
            applyChatMutation(from: from, to: to, messageId: messageId, groupId: gid) { msg in
                msg.content = content
                msg.isEdited = true
            }
            postChat("chatMessageEdited", ["messageId": messageId, "from": from, "to": to,
                                           "content": content, "groupId": gid as Any])

        case "chat-delete":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String else { return }
            let to = json["to"] as? String ?? username ?? ""
            let gid = json["groupId"] as? String
            applyChatMutation(from: from, to: to, messageId: messageId, groupId: gid) { msg in
                msg.isDeleted = true
                msg.content = "Správa bola vymazaná"
            }
            postChat("chatMessageDeleted", ["messageId": messageId, "from": from, "to": to,
                                            "groupId": gid as Any])

        case "chat-reaction":
            guard let messageId = json["messageId"] as? String,
                  let from = json["from"] as? String else { return }
            let to = json["to"] as? String ?? username ?? ""
            let emoji = json["emoji"] as? String ?? ""
            let gid = json["groupId"] as? String
            applyChatMutation(from: from, to: to, messageId: messageId, groupId: gid) { msg in
                if emoji.isEmpty {
                    msg.reactions.removeValue(forKey: from)
                } else {
                    msg.reactions[from] = emoji
                }
            }
            postChat("chatMessageReaction", ["messageId": messageId, "from": from, "to": to,
                                             "emoji": emoji, "groupId": gid as Any])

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
        let groupId = json["groupId"] as? String

        let msg = ChatMessage(id: messageId, from: from, to: to, content: content,
                              timestamp: ts, isMine: from == myId, kind: kind, filename: filename,
                              groupId: groupId)

        sendChatAck(messageId: messageId)

        let conversationId = groupId.map { ConversationId.group($0) }
            ?? ConversationId.direct(from, to)
        LocalChatStore.shared.append(msg, conversationId: conversationId)

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .chatMessageReceived, object: msg)
        }
    }

    /// Nájde správu v lokálnej histórii a aplikuje na ňu zmenu (edit/delete/reakcia).
    /// Beží nezávisle od toho, či je ChatViewModel otvorený.
    private func applyChatMutation(from: String, to: String, messageId: String,
                                   groupId: String? = nil,
                                   _ mutate: (inout ChatMessage) -> Void) {
        let conversationId = groupId.map { ConversationId.group($0) }
            ?? ConversationId.direct(from, to)
        var all = LocalChatStore.shared.load(conversationId: conversationId)
        guard let index = all.firstIndex(where: { $0.id == messageId }) else { return }
        mutate(&all[index])
        LocalChatStore.shared.save(all, conversationId: conversationId)
    }

    private func postChat(_ name: String, _ userInfo: [String: Any]) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: NSNotification.Name(name), object: nil, userInfo: userInfo)
        }
    }
}
