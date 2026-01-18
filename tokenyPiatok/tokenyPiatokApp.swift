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
                    // Inicializácia Clerku
                    clerk.configure(
                        publishableKey: "pk_test_bm90YWJsZS1zYXdmbHktMTcuY2xlcmsuYWNjb3VudHMuZGV2JA"
                    )
                    
                    do {
                        try await clerk.load()
                        print("✅ Clerk loaded")

                    } catch {
                        print("❌ Clerk load error: \(error)")
                    }
                    
                    // 🔥 NEROBÍME tu retry VoIP tokenu
                    // Už je vyriešený v AppDelegate — tam to patrí.
                    // Tu by vznikala duplicita / race conditions.
                    
                    if clerk.user == nil {
                        print("⚠️ Clerk.user == nil po Clerk.load()")
                    }
                }
        }
    }
}
