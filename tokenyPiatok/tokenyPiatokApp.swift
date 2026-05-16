import SwiftUI
import Clerk

@main
struct TokenyPiatokApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var clerk = Clerk.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(\.clerk, clerk)
                .task {
                    clerk.configure(
                        publishableKey: "pk_test_bm90YWJsZS1zYXdmbHktMTcuY2xlcmsuYWNjb3VudHMuZGV2JA"
                    )

                    do {
                        try await clerk.load()
                        print("✅ Clerk loaded")

                        if let user = clerk.user {
                            print("👤 [App] User logged in — bootstrapping CallController")
                            // 🔥 Bootstrap CallController so správnymi credentials
                            await MainActor.run {
                                CallController.shared.bootstrap(
                                    userId: user.id,
                                    userName: user.username ?? user.firstName ?? "User"
                                )
                            }
                            NotificationCenter.default.post(
                                name: NSNotification.Name("clerkUserReady"),
                                object: nil
                            )
                        }
                    } catch {
                        print("❌ Clerk load error: \(error)")
                    }

                    if clerk.user == nil {
                        print("⚠️ Clerk.user == nil po Clerk.load()")
                    }
                }
        }
    }
}
