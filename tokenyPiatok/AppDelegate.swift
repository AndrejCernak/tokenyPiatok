import UIKit
import PushKit
import AVFoundation
import UserNotifications

class AppDelegate: NSObject, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        print("🚀 AppDelegate didFinishLaunchingWithOptions")

        MainActor.assumeIsolated {
            CallController.shared.bootstrapFromPersistedIfNeeded()
        }

        WebRTCManager.prewarm()

        setupRemoteNotifications(application)
        requestMicrophonePermission()
        PushRegistryManager.shared.start()

        Task { @MainActor in
            if AuthManager.shared.isLoggedIn {
                await retryRegisterStoredTokens()
            }
        }

        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        Task { @MainActor in
            await checkNotificationPermission()
        }
    }

    // MARK: - Notification Permission

    private func checkNotificationPermission() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()

        switch settings.authorizationStatus {
        case .notDetermined:
            let granted = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
            if granted != true {
                await MainActor.run { showNotificationRequiredAlert() }
            }
        case .denied:
            await MainActor.run { showNotificationRequiredAlert() }
        case .authorized, .provisional, .ephemeral:
            break
        @unknown default:
            break
        }
    }

    @MainActor
    private func showNotificationRequiredAlert() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let vc = scene.windows.first?.rootViewController else { return }

        guard !(vc.presentedViewController is UIAlertController) else { return }

        let alert = UIAlertController(
            title: "Vyžadujú sa upozornenia",
            message: "Táto aplikácia vyžaduje povolenie upozornení pre správne fungovanie. Prosím povoľ ich v Nastaveniach.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Otvoriť Nastavenia", style: .default) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        })
        vc.present(alert, animated: true)
    }

    // MARK: - Remote Notifications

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
            if AuthManager.shared.isLoggedIn {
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
        if let id = userInfo["email_from"] as? String {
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

    // MARK: - Microphone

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

    // MARK: - Device Registration

    private func retryRegisterStoredTokens() async {
        let voipToken = UserDefaults.standard.string(forKey: "lastVoipToken")
        let apnsToken = UserDefaults.standard.string(forKey: "lastApnsToken")

        if voipToken != nil || apnsToken != nil {
            await registerDevice(voipToken: voipToken, apnsToken: apnsToken)
        }
    }

    @MainActor
    private func registerDevice(voipToken: String? = nil, apnsToken: String? = nil) async {
        let finalVoip = voipToken ?? UserDefaults.standard.string(forKey: "lastVoipToken")
        let finalApns = apnsToken ?? UserDefaults.standard.string(forKey: "lastApnsToken")

        guard let url = URL(string: "https://bcservices.f.frappe.cloud/api/method/bcservices.api.device.register_device"),
              var request = AuthManager.shared.authorizedRequest(url: url, method: "POST") else { return }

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
