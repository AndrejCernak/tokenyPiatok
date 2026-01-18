import SwiftUI
import AVFoundation
import Clerk

// MARK: - Data Models

struct AdminClient: Identifiable, Decodable {
    let id: String?
    let username: String?
    let devices: [Device]
    let tokens: [Token]

    private enum CodingKeys: String, CodingKey {
        case id = "clerk_id"
        case username
        case devices
        case tokens
    }
    
    struct Device: Decodable {
        let voipToken: String?
        let updatedAt: String?
        
        private enum CodingKeys: String, CodingKey {
            case voipToken = "voip_token"
            case updatedAt = "modified"
        }
    }
    
    struct Token: Decodable {
        let minutesRemaining: Int?
        let status: String?
        
        private enum CodingKeys: String, CodingKey {
            case minutesRemaining = "minuty_ostavajuce"
            case status = "stav"
        }
    }
}

struct RootResponse: Decodable {
    let message: AdminClientsResponse
}

struct AdminClientsResponse: Decodable {
    let success: Bool
    let clients: [AdminClient]
}

// MARK: - WHATSAPP STYLE VARIABLES
private let whatsappGreen = Color(red: 0.15, green: 0.85, blue: 0.46)

// MARK: - AdminView
struct AdminView: View {
    let user: User

    @State private var clients: [AdminClient] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    @State private var searchText = ""

    @State private var joined = false
    @State private var calling = false
    @State private var isMuted = false
    @State private var isSpeakerOn = false
    @State private var callActive = false
    @State private var showCallScreen = false
    @State private var rtc: WebRTCManager?
    @State private var signaling = SignalingClient.shared
    @StateObject private var callManager = CallManager.shared
    @State private var callUUID: UUID?
    @State private var currentAdvisorName: String = "Klient"
    @Environment(\.clerk) private var clerk
    @Environment(\.openURL) private var openURL
    @State private var exchangeLoading = false


    private let apiBase = "https://bcservices.f.frappe.cloud/api/method/bcservices.api"
    private let signalingURL = URL(string: "wss://signalingserver-f98f.onrender.com/ws")!

    var body: some View {
        NavigationView {
            ZStack {
                Color(.systemBackground).ignoresSafeArea()

                VStack(spacing: 0) {

                    // Header
                    HStack {
                        Text("Klienti")
                            .font(.largeTitle)
                            .bold()

                        Spacer()

                        Button(action: {
                            openTokenExchangeEndpoint()
                        }) {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .disabled(exchangeLoading)
                        .opacity(exchangeLoading ? 0.5 : 1)

                        Button(action: { Task { try? await clerk.signOut() } }) {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)

                    // 🔍 SEARCH BAR
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)

                        TextField("Hľadať klienta...", text: $searchText)
                            .autocorrectionDisabled(true)
                            .textInputAutocapitalization(.never)

                        if !searchText.isEmpty {
                            Button(action: { searchText = "" }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(12)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                    .padding(.horizontal)

                    Divider()

                    if isLoading {
                        ProgressView().padding(.top, 50)
                        Spacer()
                    } else if let err = errorMessage {
                        Text(err)
                            .foregroundColor(.red)
                            .padding(.top, 20)
                        Spacer()
                    } else {
                        let filteredClients = clients.filter {
                            searchText.isEmpty ||
                            ($0.username ?? "").lowercased().contains(searchText.lowercased())
                        }

                        if filteredClients.isEmpty {
                            Text("Žiadni klienti na zobrazenie.")
                                .foregroundStyle(.secondary)
                                .padding(.top, 40)
                            Spacer()
                        } else {
                            ScrollView {
                                LazyVStack(spacing: 12) {
                                    ForEach(filteredClients) { c in
                                        clientRow(client: c)
                                    }
                                }
                                .padding(.horizontal)
                                .padding(.top, 10)
                            }
                        }
                    }
                }
            }
            .onAppear {
                fetchClients()
                setupCallKitHandlersForIncoming()
            }
            .fullScreenCover(isPresented: $showCallScreen) {
                CallScreen(
                    isPresented: $showCallScreen,
                    isMuted: $isMuted,
                    isSpeakerOn: $isSpeakerOn,
                    callActive: $callActive,
                    otherPartyName: UserDefaults.standard.string(forKey: "otherPartyName") ?? "Neznámy",
                    rtc: rtc,
                    onHangup: {
                                // 1. Pošleme info na server
                                if let callId = UserDefaults.standard.string(forKey: "activeCallId") {
                                    SignalingClient.shared.sendHangup(callId: callId)
                                }
                                
                                // 2. ✅ KĽÚČOVÁ ZMENA: Vypneme CallKit u Admina cez activeUUID
                                if let u = activeUUID() {
                                    callManager.endCall(uuid: u)
                                }
                                
                                // 3. Upraceme UI
                                hangup()
                            },
                            onMuteToggle: { enabled in rtc?.setMicrophoneEnabled(!enabled) },
                            onSpeakerToggle: { enabled in
                                let session = AVAudioSession.sharedInstance()
                                try? session.overrideOutputAudioPort(enabled ? .speaker : .none)
                            }
                        )
                    }
        }
    }

    // MARK: - WhatsApp Client Row
    @ViewBuilder
    private func clientRow(client c: AdminClient) -> some View {

        let totalMinutes = c.tokens
            .filter { $0.status == "active" }
            .compactMap { $0.minutesRemaining }
            .reduce(0, +)

        HStack(spacing: 16) {

            // Avatar Circle with Initial
            ZStack {
                Circle()
                    .fill(Color.gray.opacity(0.15))
                    .frame(width: 52, height: 52)

                Text(c.username?.prefix(1).uppercased() ?? "?")
                    .font(.title2)
                    .bold()
                    .foregroundColor(.primary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(c.username ?? "Neznámy používateľ")
                    .font(.headline)

                Text("Minúty: \(totalMinutes)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let vt = c.devices.first?.voipToken, !vt.isEmpty {
                    Text("VoIP OK")
                        .font(.caption2)
                        .foregroundColor(.green)
                } else {
                    Text("Bez VoIP tokenu")
                        .font(.caption2)
                        .foregroundColor(.red)
                }
            }

            Spacer()

            Button(action: {
                guard let id = c.id else {
                    print("❌ Tento klient nemá clerk_id → nemôžem volať")
                    return
                }

                UserDefaults.standard.set(c.username ?? "Klient", forKey: "otherPartyName")
                startOutgoingCall(to: id, calleeDisplay: c.username ?? "Klient")
            })
 {
                Image(systemName: "phone.fill")
                    .foregroundColor(.white)
                    .font(.system(size: 16, weight: .bold))
                    .padding(14)
                    .background(whatsappGreen)
                    .clipShape(Circle())
            }
            .disabled(c.devices.first?.voipToken == nil || calling)
            .opacity(c.devices.first?.voipToken == nil ? 0.4 : 1.0)
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemBackground)))
    }

    private func openTokenExchangeEndpoint() {
        exchangeLoading = true

        Task {
            defer { exchangeLoading = false }

            guard let session = Clerk.shared.session else {
                print("❌ Clerk session missing")
                return
            }

            guard let tokenResource = try? await session.getToken() else {
                print("❌ Failed to get Clerk token")
                return
            }

            let jwt = tokenResource.jwt

            guard var components = URLComponents(string: "\(apiBase).auth.sso") else {
                print("❌ Invalid SSO url")
                return
            }

            components.queryItems = [
                URLQueryItem(name: "token", value: jwt)
            ]

            guard let url = components.url else {
                print("❌ Failed to build SSO url")
                return
            }

            await MainActor.run {
                openURL(url) // otvorí Frappe endpoint -> ten redirectne na burzu
            }
        }
    }

    
    // MARK: - Fetch Clients
    private func fetchClients() {
        guard let url = URL(string: "\(apiBase).admin.list_clients") else { return }
        isLoading = true
        errorMessage = nil

        Task {
            guard let session = Clerk.shared.session else {
                await MainActor.run {
                    self.errorMessage = "Clerk session missing"
                    self.isLoading = false
                }
                return
            }

            guard let tokenResource = try? await session.getToken() else {
                await MainActor.run {
                    self.errorMessage = "Unable to get Clerk token"
                    self.isLoading = false
                }
                return
            }

            let jwt = tokenResource.jwt

            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")

            do {
                let (data, response) = try await URLSession.shared.data(for: req)

                // 🔥 Log status code
                if let http = response as? HTTPURLResponse {
                    print("📡 list_clients STATUS:", http.statusCode)
                }

                // 🔥 Log raw JSON from server
                let raw = String(data: data, encoding: .utf8) ?? "nil"
                print("📡 list_clients RAW:\n\(raw)")

                // 🔥 Try decode
                let decoded = try JSONDecoder().decode(RootResponse.self, from: data)

                await MainActor.run {
                    let adminId = user.id  // aktuálne prihlásený admin
                    self.clients = decoded.message.clients.filter { $0.id != adminId }
                    self.isLoading = false
                }

            } catch {
                // 🔥 Log decode or network error
                print("❌ fetchClients ERROR:", error)

                await MainActor.run {
                    self.errorMessage = "Chyba načítania"
                    self.isLoading = false
                }
            }
        }
    }

    private func sendEndToServer(callId: String) {
        Task { @MainActor in
            guard let url = URL(string: "\(apiBase).call.end") else { return }
            
            // 1. Získame session z Clerku
            guard let session = Clerk.shared.session else {
                print("❌ Žiadna aktívna session v Clerk")
                return
            }
            
            do {
                // 2. Získame token (tu vznikala chyba)
                let tokenResource = try await session.getToken()
                
                // 3. Bezpečne skontrolujeme, či tokenResource nie je nil a vytiahneme jwt
                guard let jwt = tokenResource?.jwt else {
                    print("❌ Nepodarilo sa získať JWT z tokenu")
                    return
                }

                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")

                let body: [String: Any] = ["callId": callId]
                req.httpBody = try? JSONSerialization.data(withJSONObject: body)

                let (data, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse {
                    print("🌐 /call.end Status: \(http.statusCode)")
                }
            } catch {
                print("❌ call.end error: \(error.localizedDescription)")
            }
        }
    }
    
    // MARK: - Outgoing Call
    private func startOutgoingCall(to calleeId: String, calleeDisplay: String) {
        guard let url = URL(string: "\(apiBase).call.start") else { return }

        let uuid = UUID()
        callUUID = uuid

        callManager.startCall(uuid: uuid, handle: calleeDisplay)
        callManager.reportOutgoingCallConnecting(uuid: uuid)
        AudioManager.shared.playRingtone()
        showCallScreen = true
        callActive = false

        Task {
            guard let session = Clerk.shared.session else { return }
            guard let tokenResource = try? await session.getToken() else { return }
            let jwt = tokenResource.jwt

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(jwt)", forHTTPHeaderField: "X-Clerk-Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let body: [String: Any] = [
                "callerId": user.id,
                "callerName": user.username ?? "Admin",
                "advisorId": calleeId
            ]

            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                guard
                    let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let msg = obj["message"] as? [String: Any],
                    let ok = msg["success"] as? Bool, ok,
                    let callId = msg["callId"] as? String
                else { return }

                UserDefaults.standard.set(callId, forKey: "activeCallId")
                connectToSignaling(callId: callId)
                SignalingClient.shared.sendCall(callId: callId, callerName: user.username ?? "Admin")
                calling = true

            } catch {
                print("❌ startOutgoingCall error:", error.localizedDescription)
            }
        }
    }

    // MARK: - Incoming call
        private func setupCallKitHandlersForIncoming() {
            callManager.onAnswer = {
                let sig = SignalingClient.shared
                signaling = sig
                rtc = WebRTCManager(signaling: sig)
                
                // ✅ Načítanie mena, ktoré uložil PushRegistryManager pre zobrazenie v UI
                if let savedName = UserDefaults.standard.string(forKey: "otherPartyName") {
                    self.currentAdvisorName = savedName
                } else {
                    self.currentAdvisorName = "Klient" // Fallback
                }

                rtc?.onSpeakerChanged = { enabled in self.isSpeakerOn = enabled }
                rtc?.onMuteChanged = { muted in self.isMuted = muted }
                
                if let callId = UserDefaults.standard.string(forKey: "activeCallId") {
                    sig.connect(roomId: callId, username: user.id)
                    sig.sendAccept(callId: callId)
                    
                    // Po pripojení nastavíme onCallEnded, aby sme vedeli reagovať počas hovoru
                    sig.onCallEnded = { _ in
                        DispatchQueue.main.async {
                            if let u = self.activeUUID() {
                                self.callManager.reportCallEnded(uuid: u, reason: .remoteEnded)
                            }
                            self.hangup()
                        }
                    }
                }
                
                joined = true
                calling = true
                callActive = true
                showCallScreen = true
                AudioManager.shared.stopRingtone()
            }
            
            // ✅ Handler pre situáciu, keď klient zruší hovor ešte predtým, než ho Admin zdvihne (zatiaľ čo zvoní)
            SignalingClient.shared.onCallEnded = { _ in
                DispatchQueue.main.async {
                    if let u = self.activeUUID() {
                        // Toto vypne vibrovanie/zvonenie CallKitu na obrazovke
                        self.callManager.reportCallEnded(uuid: u, reason: .remoteEnded)
                    }
                    self.hangup()
                }
            }
            
            callManager.onAudioActivated = {
                rtc?.reactivateAfterCallKit()
            }
            
            callManager.onEnd = {
                hangup()
            }
            
            callManager.onSendHangup = {
                if let callId = UserDefaults.standard.string(forKey: "activeCallId") {
                    SignalingClient.shared.sendHangup(callId: callId)
                }
            }
        }

    // MARK: - Signaling
    private func connectToSignaling(callId: String) {
        let sig = SignalingClient.shared
        signaling = sig
        rtc = WebRTCManager(signaling: sig)
        sig.connect(roomId: callId, username: user.id)

        joined = true

        sig.onCallAccepted = { _ in
            AudioManager.shared.stopRingtone()
            if let uuid = callUUID {
                callManager.reportOutgoingCallConnected(uuid: uuid)
            }
            rtc?.startCall()
            calling = true
            callActive = true
        }

        // ✅ ZMENA TU:
        sig.onCallEnded = { _ in
            DispatchQueue.main.async {
                if let u = self.activeUUID() {
                    self.callManager.reportCallEnded(uuid: u, reason: .remoteEnded)
                }
                self.hangup()
            }
        }
    }

    // MARK: - Hangup
    private func hangup() {
        // 1. Vytiahneme ID hovoru z UserDefaults predtým, než ho resetCallState vymaže
        let activeCallId = UserDefaults.standard.string(forKey: "activeCallId") ?? ""
        
        // 2. Odošleme informáciu na server (ak ID existuje)
        if !activeCallId.isEmpty {
            sendEndToServer(callId: activeCallId)
        }

        // 3. WebRTC a Signaling cleanup
        rtc?.leave()
        SignalingClient.shared.close()

        // 4. CallKit ukončenie
        if let uuid = callUUID {
            callManager.endCall(uuid: uuid)
        }

        // 5. Audio cleanup
        AudioManager.shared.stopRingtone()
        AudioManager.shared.resetAudioSession()
        
        // 6. Reset UI a vymazanie UserDefaults
        resetCallState()
        
        // 7. Notifikácia pre ClientView (v AdminView neublíži, v ClientView aktualizuje minúty)
        NotificationCenter.default.post(name: .init("RefreshBalance"), object: nil)
    }


    private func resetCallState() {
            calling = false
            joined = false
            callActive = false
            rtc = nil
            callUUID = nil
            isMuted = false
            isSpeakerOn = false
            showCallScreen = false

            UserDefaults.standard.removeObject(forKey: "activeCallId")
            UserDefaults.standard.removeObject(forKey: "otherPartyName")
            UserDefaults.standard.removeObject(forKey: "activeCallUUID")
        }
    
    private func activeUUID() -> UUID? {
        if let u = callUUID { return u }
        if let s = UserDefaults.standard.string(forKey: "activeCallUUID"),
           let u = UUID(uuidString: s) { return u }
        return nil
    }
}
