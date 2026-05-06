import SwiftUI
import AVFoundation
import Clerk


struct ClientView: View {
    let user: User

    @ObservedObject private var coordinator = CallCoordinator.shared
    @StateObject private var callManager = CallManager.shared

    @Environment(\.clerk) private var clerk
    @Environment(\.openURL) private var openURL
    @State private var exchangeLoading = false
    @AppStorage("totalMinutes") private var totalMinutes: Int = 0
    @State private var showNoMinutesAlert = false

    private var isFriday: Bool {
        Calendar.current.component(.weekday, from: Date()) == 6
    }

    private var canCallAdvisor: Bool {
        !isFriday || totalMinutes > 0
    }

    private let apiBase = "https://bcservices.f.frappe.cloud/api/method/bcservices.api"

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
                .disabled(coordinator.showCallScreen || !canCallAdvisor)
                .opacity((coordinator.showCallScreen || !canCallAdvisor) ? 0.6 : 1)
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

                Button(role: .destructive) {
                    deleteAccount()
                } label: {
                    Text("Vymazať účet")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.red)
                }
                .padding(.top, 12)
            }
            .padding(.top, 20)
            .navigationBarHidden(true)
            .fullScreenCover(isPresented: $coordinator.showCallScreen) {
                CallScreen(
                    isPresented: $coordinator.showCallScreen,
                    isMuted: $coordinator.isMuted,
                    isSpeakerOn: $coordinator.isSpeakerOn,
                    callActive: $coordinator.callActive,
                    otherPartyName: coordinator.otherPartyName,
                    rtc: coordinator.rtc,
                    onHangup: {
                        coordinator.hangup()
                    },
                    onMuteToggle: { enabled in
                        coordinator.rtc?.setMicrophoneEnabled(!enabled)
                    },
                    onSpeakerToggle: { enabled in
                        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(enabled ? .speaker : .none)
                    }
                )
            }
        }
    }

    // MARK: - Helpers

    private func initials(from name: String?) -> String {
        guard let name = name, !name.isEmpty else { return "?" }
        return String(name.prefix(1)).uppercased()
    }

    // MARK: - Outgoing Call

    private func startOutgoingCall() {
        guard let url = URL(string: "\(apiBase).call.start") else { return }

        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: "activeCallUUID")

        coordinator.prepareOutgoingCall(uuid: uuid, placeholderName: "Pripájanie...")
        callManager.startCall(uuid: uuid, handle: "Admin")
        callManager.reportOutgoingCallConnecting(uuid: uuid)
        AudioManager.shared.playRingtone()

        Task {
            guard let session = Clerk.shared.session,
                  let tokenResource = try? await session.getToken() else { return }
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
                let (data, _) = try await URLSession.shared.data(for: req)

                guard let anyJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                let payload = anyJSON["message"] as? [String: Any] ?? anyJSON

                if let ok = payload["success"] as? Bool, !ok {
                    await MainActor.run {
                        showNoMinutesAlert = true
                        coordinator.hangup()
                    }
                    return
                }

                guard let callId = payload["callId"] as? String else { return }
                let advisorName = (payload["advisorName"] as? String) ?? "Poradca"

                await MainActor.run {
                    UserDefaults.standard.set(callId, forKey: "activeCallId")
                    coordinator.beginOutgoingCall(uuid: uuid, callId: callId, advisorName: advisorName, userId: user.id)
                    SignalingClient.shared.sendCall(callId: callId, callerName: user.username ?? "Client")
                }
            } catch {
                print("❌ startOutgoingCall error: \(error.localizedDescription)")
                await MainActor.run { coordinator.hangup() }
            }
        }
    }

    // MARK: - Token Exchange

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

            await MainActor.run { openURL(url) }
        }
    }

    // MARK: - Delete Account

    private func deleteAccount() {
        Task {
            do {
                guard let currentUser = clerk.user else {
                    print("❌ Žiadny používateľ na vymazanie")
                    return
                }
                try await currentUser.delete()
                print("✅ Účet bol úspešne vymazaný")
            } catch {
                print("❌ Chyba pri mazaní účtu: \(error.localizedDescription)")
            }
        }
    }
}
