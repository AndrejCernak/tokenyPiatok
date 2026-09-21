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
        AppLog.warn("PUSH-TOKEN-NEPLATNY", ["poznamka": "systém zrušil VoIP token, hovory nemusia zvoniť"])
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

        // Zastaraný push: iOS doručí nedoručený VoIP push až pri ďalšom spustení
        // appky (typicky po inštalácii z Xcode) — bez tejto kontroly by zazvonil
        // hovor, ktorý dávno skončil. Backend posiela čas vzniku hovoru.
        let startedAt = (dict["startedAt"] as? Double) ?? (dict["startedAt"] as? NSNumber)?.doubleValue
        let age = startedAt.map { Date().timeIntervalSince1970 - $0 }
        if let age, age > 60 {
            print("🗑️ Zahadzujem zastaraný push (\(Int(age)) s starý) pre \(callId)")
            callManager.reportIncomingCall(uuid: uuid, handle: callerName) { [weak self] _ in
                self?.callManager.reportCallEnded(uuid: uuid, reason: .failed)
                completion()
            }
            return
        }

        // 🔥 SYNCHRÓNNE — musí dobehnúť PRED reportIncomingCall,
        // inak na rýchlom Accept by accept signál šiel skôr ako je signaling pripravený.
        // Rozhodnutie: .ring / .duplicate / .busy — pri posledných dvoch
        // NEprepisujeme activeCallUUID a zvonenie hneď ukončíme.
        let decision = MainActor.assumeIsolated {
            CallController.shared.prepareForIncomingPush(
                callId: callId,
                callerName: callerName,
                callerId: callerId
            )
        }
        let shouldRing = (decision == .ring)

        if shouldRing {
            UserDefaults.standard.set(uuid.uuidString, forKey: "activeCallUUID")
        }

        // CallKit musí byť zavolaný synchrónne (5s timeout od iOS) — aj pri
        // obsadenom stave, inak by iOS appku zabil. Obsadené hneď ukončíme.
        callManager.reportIncomingCall(uuid: uuid, handle: callerName) { [weak self] error in
            if let error = error {
                AppLog.error("CALLKIT-CHYBA", ["call": callId, "chyba": error.localizedDescription])
            } else if shouldRing {
                print("✅ CallKit zazvonil pre UUID: \(uuid.uuidString)")
            } else {
                // Zvonenie hneď ukončíme. Zmeškaný hovor zapíšeme LEN keď sme naozaj
                // telefonovali s niekým iným — duplicitná kópia toho istého pushu
                // by inak pridala neexistujúci zmeškaný hovor.
                print("📵 \(decision) — reporting call as ended immediately")
                self?.callManager.reportCallEnded(
                    uuid: uuid,
                    reason: decision == .busy ? .unanswered : .answeredElsewhere
                )
                if decision == .busy {
                    MissedCallStore.increment(for: callerId)
                }
            }
            completion()
        }
    }

    @MainActor
    private func registerDevice(voipToken: String) async {
        guard let url = URL(string: "\(AppConfig.apiBase).device.register_device"),
              var request = AuthManager.shared.authorizedRequest(url: url, method: "POST") else {
            return
        }

        request.addValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload: [String: Any] = ["voip_token": voipToken]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await URLSession.shared.data(for: request)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                AppLog.ok("PUSH-REGISTRACIA", ["typ": "voip"])
            } else {
                AppLog.error("PUSH-REGISTRACIA", ["typ": "voip", "status": status,
                                                  "odpoved": String(data: data.prefix(200), encoding: .utf8)])
            }
        } catch {
            AppLog.error("PUSH-REGISTRACIA", ["typ": "voip", "chyba": error.localizedDescription])
        }
    }
}
