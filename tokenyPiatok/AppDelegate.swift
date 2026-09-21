import UIKit
import PushKit
import AVFoundation
import UserNotifications

class AppDelegate: NSObject, UIApplicationDelegate {

    /// Email partnera, s ktorým má používateľ PRÁVE otvorený chat.
    /// ChatView ho nastaví onAppear a vynuluje onDisappear. Slúži na potlačenie
    /// banneru pri pushi, ktorý patrí do už otvoreného chatu.
    static var currentOpenChatUserId: String?
    /// Id skupiny, ktorej chat je práve otvorený (na potlačenie vlastného banneru).
    static var currentOpenGroupId: String?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        print("🚀 AppDelegate didFinishLaunchingWithOptions")

        MainActor.assumeIsolated {
            CallController.shared.clearStaleCallStateOnLaunch()
            CallController.shared.bootstrapFromPersistedIfNeeded()
            _ = GroupStore.shared   // naviaže sa na živé zmeny skupín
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
        // Badge NEnulujeme celý — číslo odráža reálne neprečítané per konverzácia.
        // Klesá až keď používateľ otvorí konkrétny chat (markChatRead).
        Task { @MainActor in
            await checkNotificationPermission()
        }
    }

    // MARK: - App Icon Badge

    /// Badge na ikone = celkový počet neprečítaných správ (riadi backend, nesie ho push,
    /// takže ho vidno aj pri zavretej appke). Keď používateľ otvorí konkrétny chat,
    /// zavoláme backend nech odpočíta neprečítané pre daného odosielateľa a nastavíme
    /// na ikonu nový celkový počet, ktorý backend vráti.
    static func markChatRead(with fromUser: String) {
        Task { @MainActor in
            guard AuthManager.shared.isLoggedIn,
                  let url = URL(string: "\(AppConfig.apiBase).notify.mark_chat_read"),
                  var request = AuthManager.shared.authorizedRequest(url: url, method: "POST")
            else { return }

            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["from_user": fromUser])

            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }

            // Frappe zabalí návratovú hodnotu do "message".
            let message = json["message"] as? [String: Any]
            let badge = (message?["badge"] as? Int) ?? (json["badge"] as? Int) ?? 0

            if #available(iOS 16.0, *) {
                try? await UNUserNotificationCenter.current().setBadgeCount(badge)
            } else {
                UIApplication.shared.applicationIconBadgeNumber = badge
            }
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

        // Skupinová správa → otvor skupinový chat
        if let groupId = userInfo["group_id"] as? String, !groupId.isEmpty {
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("openGroupChat"),
                    object: groupId
                )
            }
            completionHandler()
            return
        }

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

        guard let url = URL(string: "\(AppConfig.apiBase).device.register_device"),
              var request = AuthManager.shared.authorizedRequest(url: url, method: "POST") else { return }

        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = [:]
        if let v = finalVoip { body["voip_token"] = v }
        if let a = finalApns { body["apns_token"] = a }
        guard !body.isEmpty else { return }

        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                AppLog.ok("PUSH-REGISTRACIA", ["voip": finalVoip != nil ? "ano" : "nie",
                                               "apns": finalApns != nil ? "ano" : "nie"])
            } else {
                AppLog.error("PUSH-REGISTRACIA", ["status": status,
                                                  "odpoved": String(data: data.prefix(200), encoding: .utf8)])
            }
        } catch {
            AppLog.error("PUSH-REGISTRACIA", ["chyba": error.localizedDescription])
        }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let userInfo = notification.request.content.userInfo
        if let groupId = userInfo["group_id"] as? String,
           groupId == AppDelegate.currentOpenGroupId {
            completionHandler([])
            return
        }
        let senderId = (userInfo["email_from"] as? String) ?? (userInfo["sender_id"] as? String)

        // Ak push patrí do chatu, ktorý má používateľ PRÁVE otvorený, správu vidí
        // naživo → potlač banner a rovno označ konverzáciu za prečítanú (badge klesne).
        if let senderId, senderId == AppDelegate.currentOpenChatUserId {
            AppDelegate.markChatRead(with: senderId)
            completionHandler([])
            return
        }

        // Inak zobraz banner; badge už nastavil samotný push (celkový počet neprečítaných).
        completionHandler([.banner, .list, .sound])
    }
}
