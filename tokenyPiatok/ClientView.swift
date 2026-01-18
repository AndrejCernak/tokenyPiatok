import SwiftUI
import AVFoundation
import Clerk


struct ClientView: View {
    let user: User
    
    // MARK: - Call states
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
    
    @Environment(\.clerk) private var clerk
    @Environment(\.openURL) private var openURL
    @State private var exchangeLoading = false
    @AppStorage("totalMinutes") private var totalMinutes: Int = 0
    @State private var showNoMinutesAlert = false
    @State private var currentAdvisorName: String = "Poradca"

    private var isFriday: Bool {
        Calendar.current.component(.weekday, from: Date()) == 6  // iOS: 1=Sun ... 6=Fri
    }

    private var canCallAdvisor: Bool {
        !isFriday || totalMinutes > 0
    }


    
    private let apiBase = "https://bcservices.f.frappe.cloud/api/method/bcservices.api"
    private let signalingURL = URL(string: "wss://signalingserver-f98f.onrender.com/ws")!
    
    var body: some View {
        NavigationView {
            VStack(spacing: 28) {
                
                // MARK: - AVATAR + NAME
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color.green.opacity(0.15))
                            .frame(width: 90, height: 90)
                        
                        Text(initials(from: user.username))
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundColor(.green)
                    }
                    
                    Text(user.username ?? "Klient")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(.primary)
                }
                .padding(.top, 40)
                .transition(.opacity)
                
                // MARK: - BALANCE CARD
                VStack {
                    BalanceView()
                        .padding()
                }
                .background(Color(.secondarySystemBackground))
                .cornerRadius(20)
                .shadow(color: Color.black.opacity(0.1), radius: 8, y: 4)
                .padding(.horizontal)
                .transition(.opacity)
                
                Spacer()
                
                // MARK: - CALL BUTTON
                Button(action: {
                    guard canCallAdvisor else {
                        showNoMinutesAlert = true
                        return
                    }

                    // otherPartyName will be set from the /call.start response
                    startOutgoingCall()
                }) {
                    HStack {
                        Image(systemName: "phone.fill")
                            .font(.system(size: 20, weight: .bold))
                        Text("Zavolať poradcovi")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.green)
                    .cornerRadius(16)
                }
                .padding(.horizontal)
                .disabled(calling || !canCallAdvisor)
                .opacity((calling || !canCallAdvisor) ? 0.6 : 1)
                .alert("Nemáš minúty", isPresented: $showNoMinutesAlert) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text("V piatok je na hovor potrebný token (minúty). Dobij si účet alebo zavolaj mimo piatku.")
                }

                
                Button(action: {
                    openTokenExchangeEndpoint()
                }) {
                    HStack {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 20, weight: .bold))
                        Text(exchangeLoading ? "Presmerúvam..." : "Burza tokenov")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.blue)
                    .cornerRadius(16)
                }
                .padding(.horizontal)
                .disabled(exchangeLoading)
                .opacity(exchangeLoading ? 0.6 : 1)

                
                // MARK: - SIGN OUT
                Button("Odhlásiť") {
                    Task { try? await clerk.signOut() }
                }
                .font(.system(size: 16))
                .foregroundColor(.gray)
                .padding(.top, 4)
                
                Spacer(minLength: 40)
                

                // --- NOVÉ TLAČIDLO TU ---
                Button(role: .destructive) {
                    // Odporúčam pridať jednoduchý potvrdzovací Alert,
                    // aby sa používateľ nevymazal omylom
                    deleteAccount()
                } label: {
                    Text("Vymazať účet")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.red)
                }
                .padding(.top, 12)
                // ------------------------
            }
            .padding(.top, 20)
            .onAppear { setupCallKitHandlersForIncoming() }
            .navigationBarHidden(true)
            .fullScreenCover(isPresented: $showCallScreen) {
                CallScreen(
                    isPresented: $showCallScreen,
                    isMuted: $isMuted,
                    isSpeakerOn: $isSpeakerOn,
                    callActive: $callActive,
                    // ZMENA TU: Používame reaktívnu premennú namiesto priameho UserDefaults
                    otherPartyName: currentAdvisorName,
                    rtc: rtc,
                    onHangup: {
                        if let u = activeUUID() {
                            callManager.endCall(uuid: u)
                        } else {
                            hangup()
                        }
                    },
                    // ... zvyšok bezo zmeny
                    onMuteToggle: { enabled in
                        rtc?.setMicrophoneEnabled(!enabled)
                    },
                    onSpeakerToggle: { enabled in
                        let session = AVAudioSession.sharedInstance()
                        try? session.overrideOutputAudioPort(enabled ? .speaker : .none)
                    }
                )
            }
        }
    }
    
    // MARK: - Initials helper
    private func initials(from name: String?) -> String {
        guard let name = name, !name.isEmpty else { return "?" }
        return String(name.prefix(1)).uppercased()
    }
    private func activeUUID() -> UUID? {
        if let u = callUUID { return u }
        if let s = UserDefaults.standard.string(forKey: "activeCallUUID"),
           let u = UUID(uuidString: s) { return u }
        return nil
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
            components.queryItems = [URLQueryItem(name: "token", value: jwt)]

            guard let url = components.url else {
                print("❌ Failed to build SSO url")
                return
            }

            await MainActor.run {
                openURL(url)   // otvorí tvoj Frappe endpoint -> ten spraví redirect na burzu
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

    private func deleteAccount() {
        Task {
            do {
                // Získame aktuálneho prihláseného používateľa z Clerk
                guard let currentUser = clerk.user else {
                    print("❌ Žiadny používateľ na vymazanie")
                    return
                }
                
                // Vymazanie používateľa z Clerk databázy
                try await currentUser.delete()
                print("✅ Účet bol úspešne vymazaný")
                
                // Po vymazaní Clerk automaticky odhlási používateľa,
                // ale pre istotu môžeme zavolať resetCallState()
                resetCallState()
                
            } catch {
                print("❌ Chyba pri mazaní účtu: \(error.localizedDescription)")
            }
        }
    }
    
    
    private func startOutgoingCall() {
        guard let url = URL(string: "\(apiBase).call.start") else { return }
        
        // 1. Predbežné nastavenie UI
        let uuid = UUID()
        callUUID = uuid
        UserDefaults.standard.set(uuid.uuidString, forKey: "activeCallUUID")
        
        // Nastavíme dočasné meno, kým čakáme na odpoveď z API
        self.currentAdvisorName = "Pripájanie..."
        
        callManager.startCall(uuid: uuid, handle: "Admin")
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
                "callerName": user.username ?? "Client",
                "advisorId": "admin"
            ]
            
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                
                guard let anyJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    print("⚠️ Invalid JSON")
                    return
                }

                // Podpora pre vnorené "message" alebo top-level JSON
                let payload = anyJSON["message"] as? [String: Any] ?? anyJSON

                // Ak backend vráti success: false (napr. chýba token)
                if let ok = payload["success"] as? Bool, !ok {
                    let err = payload["error"] as? String ?? "Nemôžeš volať."
                    await MainActor.run {
                        self.showNoMinutesAlert = true
                        self.hangup()
                    }
                    return
                }

                guard let callId = payload["callId"] as? String else { return }

                // ✅ ZÍSKANIE MENA Z BACKENDU
                let advisorName = (payload["advisorName"] as? String) ?? "Poradca"
                
                await MainActor.run {
                    // Aktualizujeme stavovú premennú (toto okamžite prekreslí CallScreen)
                    self.currentAdvisorName = advisorName
                    // Uložíme aj do UserDefaults pre prípad potreby inde
                    UserDefaults.standard.set(advisorName, forKey: "otherPartyName")
                    
                    print("📡 Meno poradcu prijaté: \(advisorName)")
                    
                    UserDefaults.standard.set(callId, forKey: "activeCallId")
                    connectToSignaling(callId: callId)
                    SignalingClient.shared.sendCall(callId: callId, callerName: user.username ?? "Client")
                    calling = true
                }
                
            } catch {
                print("❌ startOutgoingCall error: \(error.localizedDescription)")
                await MainActor.run { self.hangup() }
            }
        }
    }
    
    // MARK: - Incoming call
        private func setupCallKitHandlersForIncoming() {
            callManager.onAnswer = {
                let sig = SignalingClient.shared
                signaling = sig
                rtc = WebRTCManager(signaling: sig)
                
                // ✅ Načítanie mena poradcu/admina, ktorý volá klientovi
                if let savedName = UserDefaults.standard.string(forKey: "otherPartyName") {
                    self.currentAdvisorName = savedName
                } else {
                    self.currentAdvisorName = "Poradca"
                }

                rtc?.onSpeakerChanged = { enabled in self.isSpeakerOn = enabled }
                rtc?.onMuteChanged = { muted in self.isMuted = muted }
                
                if let callId = UserDefaults.standard.string(forKey: "activeCallId") {
                    sig.connect(roomId: callId, username: user.id)
                    sig.sendAccept(callId: callId)
                    
                    // Handler pre ukončenie počas aktívneho hovoru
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
            
            // ✅ Handler pre prichádzajúci hovor, ktorý druhá strana (Admin) zruší kým ešte zvoní
            SignalingClient.shared.onCallEnded = { _ in
                DispatchQueue.main.async {
                    if let u = self.activeUUID() {
                        // Toto vypne systémovú obrazovku prichádzajúceho hovoru (CallKit)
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
        
        sig.onCallEnded = { _ in
            DispatchQueue.main.async {
                // 1. Získame UUID aktívneho hovoru
                if let u = self.activeUUID() {
                    // 2. Oznámime CallKitu, že hovor skončil z druhej strany
                    self.callManager.reportCallEnded(uuid: u, reason: .remoteEnded)
                }
                
                // 3. Vyčistíme lokálny stav (RTC, UI, atď.)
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
            UserDefaults.standard.removeObject(forKey: "activeCallUUID")
            UserDefaults.standard.removeObject(forKey: "activeCallId")
            UserDefaults.standard.removeObject(forKey: "otherPartyName")
        }
}
