import SwiftUI

// MARK: - Models (zachované)

struct FrappeResponse: Codable {
    let message: AdvisorResponse
}

struct AdvisorResponse: Codable {
    let success: Bool
    let advisors: [Advisor]
}

struct Advisor: Identifiable, Codable {
    var id: String { email }
    let name: String
    let email: String
    let has_voip: Bool
}

struct ClientView: View {
    let user: AuthUser

    // 🔥 Single source of truth pre call state
    @ObservedObject private var callController = CallController.shared
    @ObservedObject private var auth = AuthManager.shared

    @State private var advisors: [Advisor] = []
    @State private var isLoadingAdvisors = false
    @State private var frappeDisplayName: String = ""

    @State private var showChat = false
    @State private var selectedAdvisorId: String = ""
    @State private var currentAdvisorName: String = "Poradca"

    @State private var isUserReady = false
    @State private var advisorsLoaded = false
    @State private var pendingChatUserId: String? = nil

    private var isWaitingToOpenChat: Bool {
        return pendingChatUserId != nil && !(isUserReady && advisorsLoaded)
    }

    @AppStorage("clientUnreadCountsData") private var clientUnreadCountsData: Data = Data()

    private var clientUnreadCounts: [String: Int] {
        get { (try? JSONDecoder().decode([String: Int].self, from: clientUnreadCountsData)) ?? [:] }
        nonmutating set {
            if let encoded = try? JSONEncoder().encode(newValue) {
                clientUnreadCountsData = encoded
            }
        }
    }

    private func normalizedId(_ id: String?) -> String {
        (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func incrementClientUnread(for userId: String?) {
        let key = normalizedId(userId)
        guard !key.isEmpty else { return }
        var current = clientUnreadCounts
        current[key, default: 0] += 1
        clientUnreadCounts = current
    }

    private func clearClientUnread(for userId: String?) {
        let key = normalizedId(userId)
        guard !key.isEmpty else { return }
        var current = clientUnreadCounts
        current[key] = 0
        clientUnreadCounts = current
    }

    private func consumePendingChat() {
        if let pending = UserDefaults.standard.string(forKey: "pendingOpenChatUserId"), !pending.isEmpty {
            pendingChatUserId = pending
            UserDefaults.standard.removeObject(forKey: "pendingOpenChatUserId")
        }
        processPendingChatIfReady()
    }

    private func processPendingChatIfReady() {
        guard isUserReady, advisorsLoaded else { return }
        guard let targetId = pendingChatUserId, !targetId.isEmpty else { return }
        let targetNorm = normalizedId(targetId)
        let currentNorm = normalizedId(selectedAdvisorId)
        if showChat && targetNorm == currentNorm {
            pendingChatUserId = nil
            return
        }
        if let advisor = advisors.first(where: { normalizedId($0.email) == targetNorm }) {
            currentAdvisorName = advisor.name
        } else {
            currentAdvisorName = "Poradca"
        }
        selectedAdvisorId = targetId
        showChat = true
        clearClientUnread(for: targetId)
        pendingChatUserId = nil
    }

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
    // Webová burza tokenov (Next.js).
    private let burzaWebBase = "https://tokeny-fe.vercel.app"

    private var versionString: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(version) (\(build))"
    }

    var body: some View {
        NavigationView {
            ZStack {
                LinearGradient(
                    colors: [Color.blue.opacity(0.12), Color(.systemBackground)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                VStack(spacing: 0) {
                    HStack {
                        let headerName = frappeDisplayName.isEmpty ? user.fullName : frappeDisplayName
                        Text("Vitaj, \(headerName) 👋")
                            .font(.title2).bold()
                        Spacer()
                        Button {
                            auth.signOut()
                        } label: {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(.primary)
                        }
                    }
                    .padding(.horizontal).padding(.top, 20).padding(.bottom, 5)
                    
                    // Verzia a build
                    HStack {
                        Text(versionString)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)

                    VStack { BalanceView().padding() }
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(20)
                        .shadow(color: Color.black.opacity(0.1), radius: 8, y: 4)
                        .padding()

                    if isFriday && totalMinutes <= 0 {
                        HStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange).font(.title3)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Je piatok – potrebujete tokeny")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.primary)
                                Text("Pre volanie v piatok musíte mať aspoň 1 token")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding()
                        .background(Color.orange.opacity(0.1))
                        .cornerRadius(12)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.orange.opacity(0.3), lineWidth: 1)
                        )
                        .padding(.horizontal)
                    }

                    if isLoadingAdvisors {
                        Spacer()
                        ProgressView("Načítavam poradcov...")
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 16) {
                                ForEach(advisors) { advisor in
                                    advisorCardRow(advisor)
                                }
                            }
                            .padding()
                        }
                    }

                    Button(action: { openTokenExchangeEndpoint() }) {
                        HStack {
                            Image(systemName: "arrow.left.arrow.right")
                            Text(exchangeLoading ? "Presmerúvam..." : "Burza tokenov")
                                .font(.system(size: 18, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.blue)
                        .cornerRadius(16)
                    }
                    .padding(.horizontal).padding(.bottom, 10)
                }

                if callController.callActive || callController.calling {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                callController.showCallScreen = true
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "phone.fill")
                                        .font(.system(size: 14, weight: .semibold))
                                    Text("Návrat k hovoru")
                                        .font(.system(.subheadline, design: .rounded))
                                        .fontWeight(.semibold)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(Capsule().stroke(.white.opacity(0.10), lineWidth: 1))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.bottom, 22).padding(.horizontal, 16)
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .animation(.easeInOut, value: callController.calling || callController.callActive)
                }

                if isWaitingToOpenChat {
                    VStack {
                        HStack(spacing: 10) {
                            ProgressView().progressViewStyle(.circular)
                            Text("Otváram chat…").font(.subheadline).fontWeight(.semibold)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                        .shadow(radius: 6).padding(.top, 12)
                        Spacer()
                    }
                    .transition(.opacity)
                    .animation(.easeInOut, value: isWaitingToOpenChat)
                }
            }
            .navigationTitle("Moji poradcovia")
            .onAppear {
                if auth.isLoggedIn {
                    isUserReady = true
                    consumePendingChat()
                }
                WebRTCManager.prewarm()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("authUserReady"))) { _ in
                isUserReady = true
                consumePendingChat()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                consumePendingChat()
            }
            .task {
                await fetchAdvisors()
                await fetchMyProfileFromFrappe()
            }
            .onReceive(NotificationCenter.default.publisher(for: .chatMessageReceived)) { notification in
                guard let msg = notification.object as? ChatMessage else { return }
                let isChattingWithSender = showChat && (normalizedId(selectedAdvisorId) == normalizedId(msg.from))
                if !isChattingWithSender {
                    incrementClientUnread(for: msg.from)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("openChatWithUserId"))) { notification in
                if let senderId = notification.object as? String {
                    let target = normalizedId(senderId)
                    let current = normalizedId(selectedAdvisorId)
                    if showChat && target == current { return }
                    pendingChatUserId = senderId
                    processPendingChatIfReady()
                }
            }
            .alert("Nemôžete volať", isPresented: $showNoMinutesAlert) {
                Button("OK", role: .cancel) {}
                Button("Kúpiť tokeny") { openTokenExchangeEndpoint() }
            } message: {
                Text("Je piatok a nemáte dostatok tokenov na volanie poradcovi. Navštívte burzu tokenov a zakúpte si tokeny.")
            }
            .alert("Hovor zlyhal", isPresented: $callController.showCallFailedAlert) {
                Button("OK") {
                    callController.callFailedReason = nil
                }
            } message: {
                Text(callController.callFailedReason ?? "Neznáma chyba")
            }
            .sheet(isPresented: $showChat) {
                NavigationView {
                    ChatView(
                        myUserId: user.email,
                        otherUserId: selectedAdvisorId,
                        callActive: callController.isInCall,
                        onReturnToCall: {
                            showChat = false
                            callController.showCallScreen = true
                        }
                    )
                    .navigationTitle(currentAdvisorName)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button("X") {
                                showChat = false
                                clearClientUnread(for: selectedAdvisorId)
                            }
                        }
                    }
                    .onAppear { clearClientUnread(for: selectedAdvisorId) }
                }
            }
            .fullScreenCover(isPresented: $callController.showCallScreen) {
                CallScreen()
            }
        }
    }

    @ViewBuilder
    private func advisorCardRow(_ advisor: Advisor) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 15) {
                ZStack {
                    Circle()
                        .fill(advisor.has_voip ? Color.green.opacity(0.15) : Color.gray.opacity(0.15))
                        .frame(width: 55, height: 55)
                    Text(initials(from: advisor.name))
                        .font(.headline)
                        .foregroundColor(advisor.has_voip ? .green : .gray)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(advisor.name).font(.system(size: 18, weight: .bold))
                    HStack(spacing: 5) {
                        Circle().fill(advisor.has_voip ? Color.green : Color.gray)
                            .frame(width: 8, height: 8)
                        Text(advisor.has_voip ? "Dostupný" : "Nedostupný")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                Spacer()
            }

            HStack(spacing: 12) {
                Button {
                    clearClientUnread(for: advisor.email)
                    self.selectedAdvisorId = advisor.email
                    self.currentAdvisorName = advisor.name
                    showChat = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Label("Napísať", systemImage: "message.fill")
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.blue.opacity(0.1))
                            .foregroundColor(.blue)
                            .cornerRadius(12)

                        if let count = clientUnreadCounts[normalizedId(advisor.email)], count > 0 {
                            Text("\(count)")
                                .font(.caption2.bold())
                                .foregroundColor(.white)
                                .frame(width: 18, height: 18)
                                .background(Color.red).clipShape(Circle())
                                .offset(x: 8, y: -8)
                        }
                    }
                }

                Button {
                    guard canCallAdvisor else {
                        showNoMinutesAlert = true
                        return
                    }
                    Task {
                        await callController.startOutgoingCall(
                            toUserId: advisor.email,
                            peerName: advisor.name
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: canCallAdvisor ? "phone.fill" : "lock.fill")
                        Text(canCallAdvisor ? "Zavolať" : (isFriday ? "Potrebné tokeny" : "Zavolať"))
                    }
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        canCallAdvisor && advisor.has_voip
                            ? Color.green
                            : Color.gray.opacity(0.3)
                    )
                    .foregroundColor(.white)
                    .cornerRadius(12)
                }
                .disabled(!advisor.has_voip || !canCallAdvisor || callController.calling || callController.callActive)
            }
        }
        .padding()
        .background(Color(.tertiarySystemBackground))
        .cornerRadius(16)
        .shadow(color: Color.black.opacity(0.05), radius: 5, x: 0, y: 2)
    }

    private func initials(from name: String?) -> String {
        guard let name = name, !name.isEmpty else { return "?" }
        return String(name.prefix(1)).uppercased()
    }

    private func openTokenExchangeEndpoint() {
        exchangeLoading = true
        Task {
            defer { exchangeLoading = false }
            guard let jwt = auth.token else { return }
            // Otvorí webovú burzu tokenov a odovzdá Frappe JWT cez /sso/callback.
            guard var components = URLComponents(string: "\(burzaWebBase)/sso/callback") else { return }
            components.queryItems = [URLQueryItem(name: "token", value: jwt)]
            guard let url = components.url else { return }
            await MainActor.run { openURL(url) }
        }
    }

    private func fetchMyProfileFromFrappe() async {
        guard let url = URL(string: "\(apiBase).me.me") else { return }
        do {
            guard let req = auth.authorizedRequest(url: url) else { return }

            struct MeResponse: Decodable {
                let success: Bool
                let client: ClientPayload?
            }
            struct ClientPayload: Decodable {
                let email: String?
                let full_name: String?
            }
            struct FrappeMeWrapper: Decodable {
                let message: MeResponse
            }

            let (data, _) = try await URLSession.shared.data(for: req)
            let decoded = try JSONDecoder().decode(FrappeMeWrapper.self, from: data)
            if decoded.message.success, let full = decoded.message.client?.full_name, !full.isEmpty {
                await MainActor.run { self.frappeDisplayName = full }
            }
        } catch {
            print("❌ fetchMyProfileFromFrappe error:", error)
        }
    }

    private func fetchAdvisors() async {
        advisorsLoaded = false
        await MainActor.run { self.isLoadingAdvisors = true }
        defer { DispatchQueue.main.async { self.isLoadingAdvisors = false } }

        guard let url = URL(string: "\(apiBase).auth.get_my_advisors") else { return }

        do {
            guard let req = auth.authorizedRequest(url: url) else { return }

            let (data, _) = try await URLSession.shared.data(for: req)
            let root = try JSONDecoder().decode(FrappeResponse.self, from: data)
            await MainActor.run {
                self.advisors = root.message.advisors
                self.advisorsLoaded = true
                self.processPendingChatIfReady()
            }
        } catch {
            print("❌ fetchAdvisors error: \(error)")
            await MainActor.run { self.advisorsLoaded = true }
        }
    }
}
