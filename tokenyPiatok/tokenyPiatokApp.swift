import SwiftUI

@main
struct TokenyPiatokApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var auth = AuthManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(auth)
                .task {
                    if let user = auth.currentUser {
                        print("👤 [App] Obnovená relácia — bootstrapping CallController")
                        CallController.shared.bootstrap(
                            userId: user.email,
                            userName: user.fullName
                        )
                        NotificationCenter.default.post(
                            name: NSNotification.Name("authUserReady"),
                            object: nil
                        )
                    } else {
                        print("⚠️ [App] Žiadna uložená relácia")
                    }
                }
        }
    }
}
