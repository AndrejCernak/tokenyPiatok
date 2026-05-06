import UIKit
import Clerk
import PushKit
import AVFoundation

class AppDelegate: NSObject, UIApplicationDelegate {
    
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        
        print("🚀 AppDelegate didFinishLaunchingWithOptions")

        // Must be set up before CallKit can deliver any answer action
        CallCoordinator.shared.setup()

        requestMicrophonePermission()

        // Registrácia VoIP push
        PushRegistryManager.shared.start()
        
        // Retry uloženého tokenu
        Task { @MainActor in
            if Clerk.shared.user != nil {
                await retryRegisterStoredToken()
            } else {
                print("⚠️ Clerk.user == nil pri štarte")
            }
        }
        
        return true
    }
    
    // MARK: - Microphone permissions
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
    
    // MARK: - Retry uloženého tokenu
    private func retryRegisterStoredToken() async {
        guard let token = UserDefaults.standard.string(forKey: "lastVoipToken") else {
            print("⚠️ retryRegisterStoredToken: No stored VoIP token")
            return
        }
        
        print("♻️ Retry with VoIP token prefix: \(token.prefix(8))")
        await registerDevice(voipToken: token)
    }
    
    
    // MARK: - Registrácia zariadenia
    private func registerDevice(voipToken: String) async {
        guard let session = Clerk.shared.session else {
            print("❌ Clerk.session == nil → cannot send device")
            return
        }
        
        guard let token = try? await session.getToken() else {
            print("❌ Clerk: Cannot get JWT token")
            return
        }
        
        let jwt = token.jwt
        
        guard let url = URL(string: "https://bcservices.f.frappe.cloud/api/method/bcservices.api.device.register_device") else {
            print("❌ Invalid backend URL")
            return
        }
        
        print("📤 Sending VoIP token to backend, prefix: \(voipToken.prefix(8))")
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        
        // Clerk Auth header
        request.setValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        
        let body: [String: Any] = [
            "voip_token": voipToken
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            
            if let http = response as? HTTPURLResponse {
                print("🌐 registerDevice HTTP Status: \(http.statusCode)")
            }
            
            if let text = String(data: data, encoding: .utf8) {
                print("📨 registerDevice Response: \(text)")
            }
            
        } catch {
            print("❌ registerDevice Error: \(error.localizedDescription)")
        }
    }
}
