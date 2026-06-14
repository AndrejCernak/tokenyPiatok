import Foundation
import PushKit
import CallKit
import UIKit

class PushRegistryManager: NSObject, PKPushRegistryDelegate {
    static let shared = PushRegistryManager()
    private let callManager = CallManager.shared
    private var registry: PKPushRegistry?

    private override init() {
        super.init()
    }

    func start() {
        print("🚀 PushRegistryManager.start()")
        let registry = PKPushRegistry(queue: DispatchQueue.main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        self.registry = registry
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didUpdate pushCredentials: PKPushCredentials,
                      for type: PKPushType) {

        let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        print("🔑 New VoIP token = \(token.prefix(12))…")

        UserDefaults.standard.set(token, forKey: "lastVoipToken")

        Task { @MainActor in
            if AuthManager.shared.isLoggedIn {
                await self.registerDevice(voipToken: token)
            }
        }
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didInvalidatePushTokenFor type: PKPushType) {
        print("❌ VoIP token invalidated by system")
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType,
                      completion: @escaping () -> Void) {

        let dict = payload.dictionaryPayload
        print("📩 PRIJATÝ PUSH: \(dict)")

        let callId = dict["callId"] as? String ?? "PENDING"
        let callerName = dict["callerName"] as? String ?? "Neznámy hovor"
        let callerId = dict["callerId"] as? String ?? ""

        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: "activeCallUUID")


        // 🔥 SYNCHRÓNNE — musí dobehnúť PRED reportIncomingCall,
        // inak na rýchlom Accept by accept signál šiel skôr ako je signaling pripravený
        MainActor.assumeIsolated {
            CallController.shared.prepareForIncomingPush(
                callId: callId,
                callerName: callerName,
                callerId: callerId
            )
        }

        // CallKit musí byť zavolaný synchrónne (5s timeout od iOS)
        callManager.reportIncomingCall(uuid: uuid, handle: callerName) { error in
            if let error = error {
                print("❌ CallKit Error: \(error.localizedDescription)")
            } else {
                print("✅ CallKit zazvonil pre UUID: \(uuid.uuidString)")
            }
            completion()
        }
    }

    @MainActor
    private func registerDevice(voipToken: String) async {
        guard let url = URL(string: "https://bcservices.f.frappe.cloud/api/method/bcservices.api.device.register_device"),
              var request = AuthManager.shared.authorizedRequest(url: url, method: "POST") else {
            return
        }

        request.addValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload: [String: Any] = ["voip_token": voipToken]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await URLSession.shared.data(for: request)
            if let http = resp as? HTTPURLResponse {
                print("🌐 registerDevice HTTP Status: \(http.statusCode)")
            }
            print("📨 registerDevice Response:", String(data: data, encoding: .utf8) ?? "nil")
        } catch {
            print("❌ registerDevice error: \(error.localizedDescription)")
        }
    }
}
