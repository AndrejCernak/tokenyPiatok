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
    @State private var showSettings = false
    @State private var showConferencePicker = false
    @State private var pendingConferenceCallees: [(id: String, name: String)] = []
    @State private var openedGroupId: String?
    @State private var showGroupCreator = false
    /// Ktorú kategóriu zoznam práve ukazuje (Všetko / Poradcovia / Skupiny).
    @State private var listFilter: MainListFilter = .all
    @ObservedObject private var groupStore = GroupStore.shared
    /// Kedy sa naposledy ťahali ľudia — návrat do appky sa môže ohlásiť aj
    /// niekoľkokrát za sebou a nemá zmysel zakaždým volať server.
    @State private var lastPeopleRefresh = Date.distantPast

    @State private var isUserReady = false
    @State private var advisorsLoaded = false
    @State private var pendingChatUserId: String? = nil

    private var isWaitingToOpenChat: Bool {
        return pendingChatUserId != nil && !(isUserReady && advisorsLoaded)
    }

    @AppStorage("clientUnreadCountsData") private var clientUnreadCountsData: Data = Data()
    @AppStorage(MissedCallStore.storageKey) private var missedCallCountsData: Data = Data()

    private var missedCallCounts: [String: Int] {
        (try? JSONDecoder().decode([String: Int].self, from: missedCallCountsData)) ?? [:]
    }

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

    @AppStorage("totalMinutes") private var totalMinutes: Int = 0
    @State private var showNoMinutesAlert = false

    private var isFriday: Bool {
        Calendar.current.component(.weekday, from: Date()) == 6
    }

    private var canCallAdvisor: Bool {
        !isFriday || totalMinutes > 0
    }

    private let apiBase = AppConfig.apiBase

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
                        // Zakladanie skupiny je dole pri zozname skupín, kde skupiny
                        // aj sú. Hore ostáva len konferenčný hovor.
                        Button {
                            showConferencePicker = true
                        } label: {
                            Image(systemName: "phone.fill")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(.primary)
                        }
                        .disabled(callController.calling || callController.callActive)
                        .opacity(callController.calling || callController.callActive ? 0.4 : 1)

                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape.fill")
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

                    FilterChipsBar(
                        options: [.all, .advisors, .groups],
                        counts: [
                            .advisors: advisors.count,
                            .groups: groupStore.groups.count
                        ],
                        selection: $listFilter
                    )
                    .padding(.bottom, 6)

                    if isLoadingAdvisors {
                        Spacer()
                        ProgressView("Načítavam poradcov...")
                        Spacer()
                    } else {
                        let showsAdvisors = listFilter.shows(.advisors) && !advisors.isEmpty
                        // Sekcia Skupiny sa ukáže vždy, keď ju filter zahŕňa — aj keď
                        // je prázdna. Je v nej tlačidlo na založenie skupiny.
                        let showsGroups = listFilter.shows(.groups)
                        let hasAnyContent = showsAdvisors || !groupStore.groups.isEmpty

                        if !hasAnyContent && !showsGroups {
                            Spacer()
                            Text(listFilter == .groups
                                 ? "Zatiaľ nemáte žiadne skupiny."
                                 : "Zatiaľ nemáte priradených poradcov.")
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                            Spacer()
                        } else {
                            ScrollView {
                                LazyVStack(spacing: 16) {
                                    if showsAdvisors {
                                        if listFilter == .all {
                                            HStack {
                                                Image(systemName: "person.text.rectangle")
                                                    .foregroundColor(.indigo)
                                                Text("Poradcovia").font(.headline)
                                                Spacer()
                                            }
                                        }
                                        ForEach(advisors) { advisor in
                                            advisorCardRow(advisor)
                                        }
                                    }

                                    if showsGroups {
                                        HStack {
                                            if listFilter == .all {
                                                Image(systemName: "person.3.fill").foregroundColor(.purple)
                                                Text("Skupiny").font(.headline)
                                            }
                                            Spacer()
                                            Button {
                                                showGroupCreator = true
                                            } label: {
                                                Label("Nová skupina", systemImage: "plus.circle.fill")
                                                    .font(.subheadline.weight(.semibold))
                                            }
                                        }
                                        .padding(.top, 4)

                                        ForEach(groupStore.groups) { g in
                                            GroupRow(group: g) { openedGroupId = g.id }
                                        }
                                        if groupStore.groups.isEmpty {
                                            Text("Zatiaľ žiadne skupiny.")
                                                .font(.footnote)
                                                .foregroundStyle(.secondary)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                }
                                .padding()
                            }
                            .refreshable { await reloadPeople(force: true) }
                        }
                    }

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
                // Vo Frappe mohol medzitým pribudnúť nový poradca.
                Task { await reloadPeople() }
            }
            .task {
                await fetchAdvisors()
                await fetchMyProfileFromFrappe()
            }
            .onReceive(NotificationCenter.default.publisher(for: .chatMessageReceived)) { notification in
                guard let msg = notification.object as? ChatMessage else { return }
                // Skupinová správa patrí skupine, nie súkromnej konverzácii
                // s odosielateľom — inak by sa počítala na nesprávnom mieste.
                if let gid = msg.groupId {
                    if AppDelegate.currentOpenGroupId != gid {
                        GroupUnreadStore.increment(for: gid)
                    }
                    return
                }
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
            } message: {
                Text("Je piatok a nemáte dostatok tokenov na volanie poradcovi.")
            }
            .alert("Hovor zlyhal", isPresented: $callController.showCallFailedAlert) {
                Button("OK") {
                    callController.callFailedReason = nil
                }
            } message: {
                Text(callController.callFailedReason ?? "Neznáma chyba")
            }
            .alert("Účastník nezdvihol", isPresented: $callController.showUnansweredAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Skúste zavolať neskôr.")
            }
            .sheet(isPresented: $showChat) {
                NavigationView {
                    ChatView(
                        myUserId: user.email,
                        otherUserId: selectedAdvisorId,
                        peerName: currentAdvisorName,
                        callActive: callController.isInCall,
                        onReturnToCall: {
                            showChat = false
                            callController.showCallScreen = true
                        }
                    )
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
            .fullScreenCover(item: $callController.callScreen) { _ in
                CallScreen()
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .sheet(item: Binding(
                get: { openedGroupId.map { OpenGroup(id: $0) } },
                set: { openedGroupId = $0?.id }
            )) { opened in
                NavigationView {
                    GroupChatScreen(myUserId: user.email, groupId: opened.id)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("openGroupChat"))) { note in
                if let gid = note.object as? String {
                    Task {
                        await groupStore.refresh()
                        openedGroupId = gid
                    }
                }
            }
            .task { await groupStore.refresh() }
            // Hovor spúšťame až v onDismiss — kým sa výber zatvára, systém by
            // prezentáciu obrazovky hovoru zahodil a používateľ by nevidel nič.
            .sheet(isPresented: $showGroupCreator) {
                GroupCreatorSheet { groupId in
                    openedGroupId = groupId
                }
            }
            .sheet(isPresented: $showConferencePicker, onDismiss: {
                let callees = pendingConferenceCallees
                pendingConferenceCallees = []
                guard !callees.isEmpty else { return }
                Task { await callController.startConferenceCall(callees: callees) }
            }) {
                ConferencePickerSheet { callees in
                    pendingConferenceCallees = callees
                }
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
                    MissedCallStore.clear(for: advisor.email)
                    Task {
                        await callController.startOutgoingCall(
                            toUserId: advisor.email,
                            peerName: advisor.name
                        )
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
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

                        if let missed = missedCallCounts[normalizedId(advisor.email)], missed > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "phone.arrow.down.left.fill")
                                    .font(.system(size: 9, weight: .bold))
                                Text("\(missed)")
                                    .font(.caption2.bold())
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.red)
                            .clipShape(Capsule())
                            .offset(x: 6, y: -8)
                        }
                    }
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

    /// Znovu natiahne poradcov a skupiny. Volá sa pri návrate do appky a pri
    /// potiahnutí zoznamu nadol — inak by sa poradca priradený vo Frappe
    /// v appke neobjavil, kým sa obrazovka nenačíta odznova.
    @MainActor
    private func reloadPeople(force: Bool = false) async {
        if !force, Date().timeIntervalSince(lastPeopleRefresh) < 5 { return }
        lastPeopleRefresh = Date()
        AppLog.info("LUDIA-REFRESH", ["kto": "klient", "sposob": force ? "potiahnutie" : "návrat do appky"])
        await fetchAdvisors(silent: true)
        await groupStore.refresh()
    }

    /// `silent` = obnovenie na pozadí, bez preblikávania načítavania.
    private func fetchAdvisors(silent: Bool = false) async {
        if !silent {
            advisorsLoaded = false
            await MainActor.run { self.isLoadingAdvisors = true }
        }
        defer { if !silent { DispatchQueue.main.async { self.isLoadingAdvisors = false } } }

        guard let url = URL(string: "\(apiBase).auth.get_my_advisors") else {
            AppLog.error("LUDIA-URL", ["endpoint": "auth.get_my_advisors"])
            return
        }

        do {
            guard let req = auth.authorizedRequest(url: url) else {
                AppLog.error("LUDIA-CHYBA", ["endpoint": "auth.get_my_advisors",
                                             "dovod": "chýba prihlásenie"])
                return
            }

            let (data, _) = try await URLSession.shared.data(for: req)
            let root = try JSONDecoder().decode(FrappeResponse.self, from: data)
            await MainActor.run {
                self.advisors = root.message.advisors
                self.advisorsLoaded = true
                ContactsStore.shared.merge(self.advisors.map {
                    CallContact(id: $0.email, name: $0.name, hasVoip: $0.has_voip)
                })
                self.processPendingChatIfReady()
            }
        } catch {
            AppLog.error("LUDIA-CHYBA", ["endpoint": "auth.get_my_advisors",
                                         "tiche": silent ? "ano" : "nie",
                                         "chyba": error.localizedDescription])
            await MainActor.run { self.advisorsLoaded = true }
        }
    }
}
