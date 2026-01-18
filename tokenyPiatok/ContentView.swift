import SwiftUI
import Clerk

struct ContentView: View {
    @Environment(\.clerk) private var clerk
    @State private var authIsPresented = false
    
    private let apiBase = "https://bcservices.f.frappe.cloud/api/method/bcservices.api"
    
    var body: some View {
        VStack {
            if let user = clerk.user {
                // PRIHLÁSENÝ → ZOBRAZ APP
                if isAdmin(user) {
                    AdminView(user: user)
                } else {
                    ClientView(user: user)
                }
                
            } else {
                // NEPRIHLÁSENÝ → nič nezobrazujeme
                Color.clear
            }
        }
        .onAppear {
            // otvor AuthView okamžite pri štarte
            if clerk.user == nil {
                authIsPresented = true
            }
        }
        .onChange(of: clerk.user?.id) { _, newUserId in
            // keď sa user prihlási → zavri sheet
            if newUserId != nil {
                authIsPresented = false
                Task {
                    await syncUser()
                    await retryVoipAndApnsTokens()
                }
            } else {
                // keď sa user odhlási → znova otvor login sheet
                authIsPresented = true
            }
        }
        .sheet(isPresented: $authIsPresented) {
            AuthView()
                .interactiveDismissDisabled()     // ❗ zakáže potiahnutie dole
        }
    }
    
    // MARK: - Helper: je admin?
    private func isAdmin(_ user: User) -> Bool {
        if let metadata = user.publicMetadata,
           let roleValue = metadata["role"],
           case let .string(role) = roleValue {
            print("🔍 User role from Clerk:", role)
            return role == "admin"
        }
        return false
    }
    
    // MARK: - SYNC USER (Clerk → Frappe)
    private func syncUser() async {
        guard let session = Clerk.shared.session else {
            print("❌ syncUser: Clerk session is nil")
            return
        }
        
        if let user = clerk.user, isAdmin(user) {
            print("ℹ️ syncUser: admin – preskakujem auth.sync_user")
            return
        }
        
        do {
            let tokenResource = try await session.getToken()
            guard let jwt = tokenResource?.jwt else { return }
            
            guard let url = URL(string: "\(apiBase).auth.sync_user") else { return }
            
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
            
            let (data, response) = try await URLSession.shared.data(for: request)
            
            if let http = response as? HTTPURLResponse {
                print("✅ sync_user status:", http.statusCode)
            }
            print("📨 sync_user response:", String(data: data, encoding: .utf8) ?? "nil")
            
        } catch {
            print("❌ syncUser error:", error.localizedDescription)
        }
    }
    
    // MARK: - Retry uložených tokenov
    private func retryVoipAndApnsTokens() async {
        let voip = UserDefaults.standard.string(forKey: "lastVoipToken")
        let apns = UserDefaults.standard.string(forKey: "lastApnsToken")
        
        if voip != nil || apns != nil {
            await sendTokens(voipToken: voip, apnsToken: apns)
        } else {
            print("⚠️ No stored VoIP/APNs tokens")
        }
    }
    
    // MARK: - Send tokens to backend
    private func sendTokens(voipToken: String?, apnsToken: String?) async {
        guard let session = Clerk.shared.session else {
            print("❌ sendTokens: No Clerk session found")
            return
        }
        
        do {
            let tokenResource = try await session.getToken()
            guard let jwt = tokenResource?.jwt else { return }
            
            guard let url = URL(string: "\(apiBase).device.register_device") else { return }
            
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "voip_token": voipToken as Any,
                "apns_token": apnsToken as Any
            ])
            
            let (data, response) = try await URLSession.shared.data(for: req)
            
            if let http = response as? HTTPURLResponse {
                print("✅ sendTokens status:", http.statusCode)
            }
            
            print("📨 sendTokens response:", String(data: data, encoding: .utf8) ?? "nil")
            
        } catch {
            print("❌ sendTokens error:", error.localizedDescription)
        }
    }
}
