import UIKit
import Clerk
import PushKit
import AVFoundation
import UserNotifications

class AppDelegate: NSObject, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        DebugLog.shared.start()    // 🔥 PRVÁ vec, ešte pred print()

        print("🚀 AppDelegate didFinishLaunchingWithOptions")

        // 🔥 SYNCHRÓNNE — musí dobehnúť pred didReceiveIncomingPushWith,
        // inak na odomknutom mobile user stihne kliknúť Accept skôr,
        // než sú nastavené CallKit callbacks
        MainActor.assumeIsolated {
            CallController.shared.bootstrapFromPersistedIfNeeded()
        }

        WebRTCManager.prewarm()

        setupRemoteNotifications(application)
        requestMicrophonePermission()
        PushRegistryManager.shared.start()

        Task { @MainActor in
            if Clerk.shared.user != nil {
                await retryRegisterStoredTokens()
            }
        }

        return true
    }

    private func setupRemoteNotifications(_ application: UIApplication) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        center.requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
            if granted {
                DispatchQueue.main.async {
                    application.registerForRemoteNotifications()
                }
            }
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
        print("🔑 New APNs (Chat) token = \(token.prefix(12))...")

        UserDefaults.standard.set(token, forKey: "lastApnsToken")

        Task { @MainActor in
            if Clerk.shared.user != nil {
                await registerDevice(apnsToken: token)
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        print("🔔 [AppDelegate] Notification clicked - Payload: \(userInfo)")

        var senderId: String? = nil
        if let id = userInfo["clerk_id_from"] as? String {
            senderId = id
        } else if let id = userInfo["sender_id"] as? String {
            senderId = id
        }

        guard let finalSenderId = senderId, !finalSenderId.isEmpty else {
            completionHandler()
            return
        }

        UserDefaults.standard.set(finalSenderId, forKey: "pendingOpenChatUserId")

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: NSNotification.Name("openChatWithUserId"),
                object: finalSenderId
            )
        }

        completionHandler()
    }

    private func requestMicrophonePermission() {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { granted in
                print(granted ? "🎙️ Mic granted" : "❌ Mic denied")
            }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                print(granted ? "🎙️ Mic granted (legacy)" : "❌ Mic denied (legacy)")
            }
        }
    }

    private func retryRegisterStoredTokens() async {
        let voipToken = UserDefaults.standard.string(forKey: "lastVoipToken")
        let apnsToken = UserDefaults.standard.string(forKey: "lastApnsToken")

        if voipToken != nil || apnsToken != nil {
            await registerDevice(voipToken: voipToken, apnsToken: apnsToken)
        }
    }

    private func registerDevice(voipToken: String? = nil, apnsToken: String? = nil) async {
        guard let session = Clerk.shared.session else { return }

        let finalVoip = voipToken ?? UserDefaults.standard.string(forKey: "lastVoipToken")
        let finalApns = apnsToken ?? UserDefaults.standard.string(forKey: "lastApnsToken")

        guard let tokenResource = try? await session.getToken() else { return }

        let jwt = tokenResource.jwt
        guard let url = URL(string: "https://bcservices.f.frappe.cloud/api/method/bcservices.api.device.register_device") else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = [:]
        if let v = finalVoip { body["voip_token"] = v }
        if let a = finalApns { body["apns_token"] = a }
        guard !body.isEmpty else { return }

        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                print("🌐 registerDevice Status: \(http.statusCode)")
            }
            if let text = String(data: data, encoding: .utf8) {
                print("📨 registerDevice Response: \(text)")
            }
        } catch {
            print("❌ registerDevice Error: \(error.localizedDescription)")
        }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
