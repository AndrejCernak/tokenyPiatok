import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var auth: AuthManager
    @State private var forceUpdateRequired = false

    private let apiBase = "https://bcservices.f.frappe.cloud/api/method/bcservices.api"

    var body: some View {
        ZStack {
            if let user = auth.currentUser {
                // PRIHLÁSENÝ → ZOBRAZ APP
                Group {
                    if user.isAdvisor {
                        AdminView(user: user)
                    } else {
                        ClientView(user: user)
                    }
                }
                .blur(radius: forceUpdateRequired ? 20 : 0)
                .disabled(forceUpdateRequired)

                if forceUpdateRequired {
                    ForceUpdateView()
                }
            } else {
                // NEPRIHLÁSENÝ → login obrazovka
                LoginView()
            }
        }
        .onAppear {
            Task { await checkForceUpdate() }
        }
        .onChange(of: auth.currentUser) { _, newUser in
            if let user = newUser {
                CallController.shared.bootstrap(
                    userId: user.email,
                    userName: user.fullName
                )
                NotificationCenter.default.post(
                    name: NSNotification.Name("authUserReady"),
                    object: nil
                )
                Task {
                    await retryVoipAndApnsTokens()
                }
            }
        }
    }

    // MARK: - Force Update Check

    private func checkForceUpdate() async {
        guard let url = URL(string: "\(apiBase).version.get_min_version") else {
            print("❌ checkForceUpdate: Invalid URL")
            return
        }

        guard let (data, _) = try? await URLSession.shared.data(from: url) else {
            print("❌ checkForceUpdate: Fetch failed")
            return
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let minVersion = message["min_version"] as? String else {
            print("❌ checkForceUpdate: Parsing failed")
            return
        }

        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        print("🔢 Current version: \(current), Min version: \(minVersion)")

        if current.compare(minVersion, options: .numeric) == .orderedAscending {
            print("⚠️ Force update required!")
            await MainActor.run {
                forceUpdateRequired = true
            }
        } else {
            print("✅ Version OK")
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
        guard let url = URL(string: "\(apiBase).device.register_device"),
              var req = auth.authorizedRequest(url: url, method: "POST") else {
            print("❌ sendTokens: No session")
            return
        }

        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "voip_token": voipToken as Any,
            "apns_token": apnsToken as Any
        ])

        do {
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
