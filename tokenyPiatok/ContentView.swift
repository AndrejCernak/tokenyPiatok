import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var auth: AuthManager
    @ObservedObject private var pinManager = PinManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var forceUpdateRequired = false
    /// Súbory nazdieľané z inej appky, čakajúce na výber príjemcu.
    @State private var shareItems: [ShareInboxItem] = []

    private let apiBase = AppConfig.apiBase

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

                // PIN zámok — nad celou appkou (hovory cez CallKit fungujú aj počas zámku)
                if pinManager.isLocked {
                    PinLockView()
                        .zIndex(10)
                        .transition(.opacity)
                }
            } else {
                // NEPRIHLÁSENÝ → login obrazovka
                LoginView()
            }
        }
        .onAppear {
            refreshShareState()
            Task { await checkForceUpdate() }
            // Poistka: registráciu zariadenia obnov pri každom štarte appky,
            // nie len pri zmene prihlásenia (server mohol o zariadenie prísť).
            if auth.isLoggedIn {
                Task { await retryVoipAndApnsTokens() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Odchod na pozadie sa len zaznamená; či sa bude pýtať PIN,
            // rozhodne interval nastavený v Nastaveniach.
            if phase == .background {
                pinManager.appDidEnterBackground()
            }
            // Návrat do appky — mohol medzitým pribudnúť zdieľaný súbor
            // alebo rozšírenie niečo odoslalo.
            if phase == .active {
                pinManager.appDidBecomeActive()
                refreshShareState()
            }
        }
        // Otvorenie zo Share rozšírenia (bfgclient://share).
        .onOpenURL { url in
            guard url.scheme == "bfgclient" else { return }
            refreshShareState()
        }
        // Výber príjemcu sa neukáže cez PIN zámok — zdieľanie ho nesmie obísť.
        .sheet(isPresented: Binding(
            get: { !shareItems.isEmpty && auth.currentUser != nil && !pinManager.isLocked },
            set: { if !$0 { shareItems = [] } }
        )) {
            if let user = auth.currentUser {
                ShareInboxSheet(items: shareItems, user: user) { shareItems = [] }
            }
        }
        .onChange(of: auth.currentUser) { _, newUser in
            if let user = newUser {
                // Čerstvé prihlásenie heslom — netreba hneď pýtať aj PIN.
                pinManager.unlock()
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

    /// Prevezme, čo spravilo Share rozšírenie: doplní odoslané správy do
    /// histórie, načíta čakajúce súbory a obnoví preň zoznam kontaktov.
    private func refreshShareState() {
        guard let user = auth.currentUser else { return }
        ShareInbox.mergeOutgoing(myEmail: user.email)
        shareItems = ShareInbox.pending()
        Task { await ShareInbox.refreshSharedConfig(user: user) }
    }

    // MARK: - Force Update Check

    private func checkForceUpdate() async {
        guard let url = URL(string: "\(apiBase).version.get_min_version") else {
            print("❌ checkForceUpdate: Invalid URL")
            return
        }

        // Retry 3× (napr. cold start bez siete)
        var data: Data? = nil
        for attempt in 1...3 {
            if let (d, _) = try? await URLSession.shared.data(from: url) {
                data = d
                break
            }
            print("❌ checkForceUpdate: Fetch failed (attempt \(attempt)/3)")
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        guard let data else { return }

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
