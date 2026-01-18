import Foundation
import PushKit
import CallKit
import Clerk

class PushRegistryManager: NSObject, PKPushRegistryDelegate {
    static let shared = PushRegistryManager()
    private let callManager = CallManager.shared
    private var registry: PKPushRegistry?
    
    private override init() {
        super.init()
    }
    
    // MARK: - Start PushKit
    func start() {
        print("🚀 PushRegistryManager.start()")
        
        let registry = PKPushRegistry(queue: DispatchQueue.main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        self.registry = registry
        
        print("📡 PKPushRegistry configured for .voIP")
    }
    
    // MARK: - Token Update
    func pushRegistry(_ registry: PKPushRegistry,
                      didUpdate pushCredentials: PKPushCredentials,
                      for type: PKPushType) {
        
        let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        print("🔑 New VoIP token = \(token.prefix(12))…")
        
        UserDefaults.standard.set(token, forKey: "lastVoipToken")
        
        Task { @MainActor in
            if let user = Clerk.shared.user {
                print("📤 Auto-sending new VoIP token for user: \(user.id)")
                await self.registerDevice(voipToken: token)
            } else {
                print("⚠️ User not logged in → token uložený a odošle sa neskôr")
            }
        }
    }
    
    // MARK: - Token invalidation
    func pushRegistry(_ registry: PKPushRegistry,
                      didInvalidatePushTokenFor type: PKPushType) {
        print("❌ VoIP token invalidated by system")
    }
    
    // MARK: - Incoming VoIP Push
    func pushRegistry(_ registry: PKPushRegistry,
                      didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType,
                      completion: @escaping () -> Void) {

        guard type == .voIP else { return }

        let dict = payload.dictionaryPayload
        print("📩 Incoming VoIP push: \(dict)")

        guard let callerId = dict["callerId"] as? String else {
            print("⚠️ Missing callerId in push payload")
            completion()
            return
        }

        // ... vnútri didReceiveIncomingPushWith ...

        let callerName = dict["callerName"] as? String ?? callerId
        let callId = dict["callId"] as? String ?? UUID().uuidString

        print("📞 Incoming Call → callId=\(callId), callerId=\(callerId)")

        // ✅ PRIDAJ TENTO RIADOK:
        UserDefaults.standard.set(callerName, forKey: "otherPartyName")

        let uuid = UUID()
        UserDefaults.standard.set(callId, forKey: "activeCallId")
        UserDefaults.standard.set(uuid.uuidString, forKey: "activeCallUUID")

        // ... zvyšok kódu ...

        // 📌 Najprv nahlásime CallKit hovor (musí byť rýchle!)
        callManager.reportIncomingCall(uuid: uuid, handle: callerName) { error in
            if let error = error {
                print("❌ CallKit incoming call error: \(error.localizedDescription)")
            } else {
                print("✅ CallKit incoming call reported")
            }
            completion()
        }

        // 📌 Až potom asynchrónne zober userId a pripoj signaling
        Task { @MainActor in
            let localUserId = Clerk.shared.user?.id ?? "unknown"

            print("🔗 Connecting to signaling with userId=\(localUserId)")

            SignalingClient.shared.connect(roomId: callId, username: localUserId)

            // 📌 Ak volajúci zruší → príde "call-ended" → odstránime CallKit obrazovku
            SignalingClient.shared.onCallEnded = { [weak self] _ in
                guard let self = self else { return }

                if let uuidStr = UserDefaults.standard.string(forKey: "activeCallUUID"),
                   let uuid = UUID(uuidString: uuidStr) {
                    print("🛑 Remote cancelled while ringing → ending CallKit call")
                    self.callManager.endCall(uuid: uuid)
                }
            }
        }
    }


    
    // MARK: - Register Device with Backend
    @MainActor
    private func registerDevice(voipToken: String) async {
        guard let _ = Clerk.shared.user else {
            print("❌ Cannot register device: Clerk.user is nil")
            return
        }
        
        guard let session = Clerk.shared.session else {
            print("❌ Cannot register device: No Clerk session available")
            return
        }
        
        guard let tokenResource = try? await session.getToken(),
              let jwt = tokenResource.jwt as String? else {
            print("❌ Failed to obtain Clerk JWT for device registration")
            return
        }
        
        guard let url = URL(string: "https://bcservices.f.frappe.cloud/api/method/bcservices.api.device.register_device") else {
            print("❌ Invalid backend URL")
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        
        let payload: [String: Any] = [
            "voip_token": voipToken
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        
        print("🌍 Sending VoIP token to backend…")
        
        do {
            let (data, resp) = try await URLSession.shared.data(for: request)
            
            if let http = resp as? HTTPURLResponse {
                print("🌐 registerDevice HTTP Status: \(http.statusCode)")
            }
            
            print("📨 registerDevice Response:",
                  String(data: data, encoding: .utf8) ?? "nil")
            
        } catch {
            print("❌ registerDevice error: \(error.localizedDescription)")
        }
    }
}
