//
//  SignalingClient.swift
//  FridayApp
//

import Foundation

final class SignalingClient {
    static let shared = SignalingClient(
        url: URL(string: "wss://signalingserver-f98f.onrender.com/ws")!
    )

    private let url: URL
    private var socket: URLSessionWebSocketTask?
    private var roomId: String?
    private var username: String?

    // ✅ Callbacks
    var onIncomingCall: ((_ callerId: String, _ callId: String) -> Void)?
    var onCallAccepted: ((_ callId: String) -> Void)?
    var onCallEnded: ((_ callId: String) -> Void)?
    var onPeerLeft: ((_ peerId: String) -> Void)?
    var onOffer: ((_ sdp: String) -> Void)?
    var onAnswer: ((_ sdp: String) -> Void)?
    var onCandidate: ((_ candidate: String, _ sdpMLineIndex: Int, _ sdpMid: String?) -> Void)?



    init(url: URL) {
        self.url = url
    }

    func connect(roomId: String, username: String) {
        // 🔁 Ak už sme pripojení do rovnakej miestnosti, nič nerob
        if let socket = socket,
           socket.state == .running,
           self.roomId == roomId {
            print("🔗 Signaling already connected to room \(roomId), reusing connection")
            return
        }
        self.roomId = roomId
        self.username = username

        let task = URLSession(configuration: .default).webSocketTask(with: url)
        self.socket = task
        task.resume()
        listen()

        let joinMsg: [String: Any] = ["type": "join", "roomId": roomId, "username": username]
        send(json: joinMsg)

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: NSNotification.Name("SignalingJoined"), object: nil)
        }

        print("🔗 Connected to signaling, room=\(roomId), username=\(username)")
    }




    func close() {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    // MARK: - Send helpers
    func sendOffer(sdp: String, callId: String) {
        let msg: [String: Any] = [
            "type": "offer",
            "sdp": sdp,
            "callId": callId
        ]
        send(json: msg)
    }

    func sendAnswer(sdp: String, callId: String) {
        let msg: [String: Any] = [
            "type": "answer",
            "sdp": sdp,
            "callId": callId
        ]
        send(json: msg)
    }

    func notifyLocalHangup() {
        guard let callId = UserDefaults.standard.string(forKey: "activeCallId") else {
            print("⚠️ notifyLocalHangup → no activeCallId")
            return
        }

        print("📞 [SignalingClient] Sending local hangup for callId=\(callId)")
        send(json: ["type": "hangup", "callId": callId])
    }


    func sendCandidate(candidate: String, sdpMLineIndex: Int, sdpMid: String?, callId: String) {
        var msg: [String: Any] = [
            "type": "candidate",
            "candidate": candidate,
            "sdpMLineIndex": sdpMLineIndex,
            "callId": callId
        ]
        if let mid = sdpMid {
            msg["sdpMid"] = mid
        }
        send(json: msg)
    }



    func sendCall(callId: String, callerName: String) {
        let msg: [String: Any] = [
            "type": "call",
            "callId": callId,
            "callerName": callerName
        ]
        send(json: msg)
    }



    func sendAccept(callId: String) {
        send(json: ["type": "accept", "callId": callId])
    }

    func sendHangup(callId: String) {
        send(json: ["type": "hangup", "callId": callId])
    }

    // MARK: - Internals
    private func listen() {
        socket?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                print("❌ WebSocket error:", error)
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleMessage(text)
                default:
                    break
                }
            }
            self.listen()
        }
    }

    private func send(json: [String: Any]) {
        guard let socket = socket else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: json)
            if let str = String(data: data, encoding: .utf8) {
                socket.send(.string(str)) { error in
                    if let error = error {
                        print("❌ WebSocket send error:", error)
                    }
                }
            }
        } catch {
            print("❌ JSON encode error:", error)
        }
    }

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
            if let cand = json["candidate"] as? String,
               let mLine = json["sdpMLineIndex"] as? Int {
                let mid = json["sdpMid"] as? String
                onCandidate?(cand, mLine, mid)
            }
        case "incoming-call":
            // robustnejšie kľúče (podľa toho čo server posiela)
            let callerId =
                (json["from"] as? String) ??
                (json["callerId"] as? String) ??
                "Unknown"

            let callerName =
                (json["callerName"] as? String) ??
                (json["fromName"] as? String) ??
                callerId

            let callId = (json["callId"] as? String) ?? ""

            UserDefaults.standard.set(callId, forKey: "activeCallId")

            // ✅ toto ti chýbalo
            UserDefaults.standard.set(callerName, forKey: "otherPartyName")
            UserDefaults.standard.set(callerId, forKey: "otherPartyId")

            // a callback nech dáva meno (alebo oboje)
            onIncomingCall?(callerId, callId) // alebo zmeň signature, viď nižšie



        case "call-accepted":
            guard let callId = json["callId"] as? String else {
                print("⚠️ call-accepted bez callId → ignorujem")
                return
            }
            UserDefaults.standard.set(callId, forKey: "activeCallId")
            onCallAccepted?(callId)



        case "call-ended":
            if let callId = json["callId"] as? String {
                onCallEnded?(callId)
            } else {
                print("⚠️ call-ended bez callId")
            }
        case "hangup":
            if let callId = json["callId"] as? String {
                onCallEnded?(callId)
            }



        case "peer-left":
            if let id = json["peerId"] as? String {
                onPeerLeft?(id)
            }

        default:
            print("ℹ️ Unknown message:", json)
        }
    }


}
