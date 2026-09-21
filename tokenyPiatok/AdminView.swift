import SwiftUI

// MARK: - Data Models (zachované)

struct AdminClient: Identifiable, Decodable {
    let id: String?
    let username: String?
    let devices: [Device]
    let tokens: [Token]

    private enum CodingKeys: String, CodingKey {
        case id = "email"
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

struct ConnectedUser: Identifiable, Decodable {
    var id: String { email }
    let name: String
    let email: String
    let has_voip: Bool
    let type: String
}

struct ConnectedUsersResponse: Decodable {
    let success: Bool
    let users: [ConnectedUser]
}

struct ConnectedUsersRootResponse: Decodable {
    let message: ConnectedUsersResponse
}

private let whatsappGreen = Color(red: 0.15, green: 0.85, blue: 0.46)

// MARK: - AdminView

struct AdminView: View {
    let user: AuthUser

    // 🔥 Single source of truth pre call state
    @ObservedObject private var callController = CallController.shared
    @ObservedObject private var auth = AuthManager.shared

    @State private var clients: [AdminClient] = []
    @State private var connectedUsers: [ConnectedUser] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool


    // Chat state
    @State private var showChat = false
    @State private var chatClientId: String?
    @State private var chatClientName: String?

    @State private var showSettings = false
    @State private var showConferencePicker = false
    @State private var pendingConferenceCallees: [(id: String, name: String)] = []
    @State private var openedGroupId: String?
    @State private var showGroupCreator = false
    /// Ktorú kategóriu zoznam práve ukazuje (Všetko / Klienti / Poradcovia / Skupiny).
    @State private var listFilter: MainListFilter = .all
    @ObservedObject private var groupStore = GroupStore.shared
    /// Kedy sa naposledy ťahali ľudia — návrat do appky sa môže ohlásiť aj
    /// niekoľkokrát za sebou a nemá zmysel zakaždým volať server.
    @State private var lastPeopleRefresh = Date.distantPast

    @State private var isUserReady = false
    @State private var clientsLoaded = false
    @State private var pendingChatUserId: String? = nil
    @State private var frappeDisplayName: String = ""

    private var isWaitingToOpenChat: Bool {
        return pendingChatUserId != nil && !(isUserReady && clientsLoaded)
    }

    @AppStorage("unreadCountsData") private var unreadCountsData: Data = Data()
    @AppStorage(MissedCallStore.storageKey) private var missedCallCountsData: Data = Data()

    private var missedCallCounts: [String: Int] {
        (try? JSONDecoder().decode([String: Int].self, from: missedCallCountsData)) ?? [:]
    }

    private func normalizedId(_ id: String?) -> String {
        (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var unreadCounts: [String: Int] {
        get {
            (try? JSONDecoder().decode([String: Int].self, from: unreadCountsData)) ?? [:]
        }
        nonmutating set {
            if let encoded = try? JSONEncoder().encode(newValue) {
                unreadCountsData = encoded
            }
        }
    }

    private func incrementUnread(for userId: String?) {
        let key = normalizedId(userId)
        guard !key.isEmpty else { return }
        var current = unreadCounts
        current[key, default: 0] += 1
        unreadCounts = current
    }

    private func clearUnread(for userId: String?) {
        let key = normalizedId(userId)
        guard !key.isEmpty else { return }
        var current = unreadCounts
        current[key] = 0
        unreadCounts = current
    }

    private func processPendingChatIfReady() {
        guard isUserReady, clientsLoaded else { return }
        guard let targetId = pendingChatUserId, !targetId.isEmpty else { return }
        let targetNorm = normalizedId(targetId)
        let currentNorm = normalizedId(chatClientId)
        if showChat && currentNorm == targetNorm {
            pendingChatUserId = nil
            return
        }
        if let client = clients.first(where: { normalizedId($0.id) == targetNorm }) {
            chatClientName = client.username ?? "Klient"
        } else if let connectedUser = connectedUsers.first(where: { normalizedId($0.email) == targetNorm }) {
            chatClientName = connectedUser.name
        } else {
            chatClientName = "Používateľ"
        }
        chatClientId = targetId
        showChat = true
        clearUnread(for: targetId)
        pendingChatUserId = nil
    }

    private func consumePendingChat() {
        if let pending = UserDefaults.standard.string(forKey: "pendingOpenChatUserId"), !pending.isEmpty {
            pendingChatUserId = pending
            UserDefaults.standard.removeObject(forKey: "pendingOpenChatUserId")
        }
        processPendingChatIfReady()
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
                                .foregroundStyle(.secondary)
                        }
                        .disabled(callController.calling || callController.callActive)
                        .opacity(callController.calling || callController.callActive ? 0.4 : 1)

                        Button(action: { showSettings = true }) {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.secondary)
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

                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                        TextField("Hľadať klienta...", text: $searchText)
                            .autocorrectionDisabled(true)
                            .textInputAutocapitalization(.never)
                            .focused($isSearchFocused)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                                isSearchFocused = false
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(12)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                    .padding(.horizontal)

                    FilterChipsBar(
                        options: [.all, .clients, .advisors, .groups],
                        counts: [
                            .clients: clientCount,
                            .advisors: advisorCount,
                            .groups: groupStore.groups.count
                        ],
                        selection: $listFilter
                    )
                    .padding(.top, 10)
                    .padding(.bottom, 4)

                    Divider()

                    if isLoading {
                        ProgressView().padding(.top, 50)
                        Spacer()
                    } else if let err = errorMessage {
                        Text(err).foregroundColor(.red).padding(.top, 20)
                        Spacer()
                    } else {
                        let filteredClients = clients.filter {
                            searchText.isEmpty ||
                            ($0.username ?? "").lowercased().contains(searchText.lowercased())
                        }
                        let filteredUsers = connectedUsers.filter {
                            searchText.isEmpty ||
                            $0.name.lowercased().contains(searchText.lowercased())
                        }
                        let filteredGroups = groupStore.groups.filter {
                            searchText.isEmpty ||
                            $0.name.lowercased().contains(searchText.lowercased())
                        }
                        // Prepojení používatelia sú KLIENTI aj PORADCOVIA — rozlišuje
                        // ich `type`. Bez toho filter „Poradcovia" ukazoval aj klientov.
                        let connectedAdvisors = filteredUsers.filter { $0.type == "advisor" }
                        // Klient, ktorý je zároveň v „Moji klienti", sa neopakuje.
                        let connectedClients = filteredUsers.filter {
                            $0.type != "advisor" && !myClientEmails.contains($0.email.lowercased())
                        }
                        // Prázdno = vo zvolenej kategórii nie je čo ukázať.
                        let showsClients = listFilter.shows(.clients)
                            && !(filteredClients.isEmpty && connectedClients.isEmpty)
                        let showsAdvisors = listFilter.shows(.advisors) && !connectedAdvisors.isEmpty
                        // Sekcia Skupiny sa ukáže vždy, keď ju filter zahŕňa — aj keď
                        // je prázdna. Je v nej tlačidlo na založenie skupiny, takže bez
                        // toho by sa prvá skupina nedala vytvoriť.
                        let showsGroups = listFilter.shows(.groups)
                        let hasAnyContent = showsClients || showsAdvisors || !filteredGroups.isEmpty

                        if !hasAnyContent && !showsGroups {
                            Text(emptyListText)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                                .padding(.top, 40)
                            Spacer()
                        } else {
                            ScrollView {
                                LazyVStack(spacing: 12) {
                                    if showsAdvisors {
                                        Section {
                                            ForEach(connectedAdvisors) { user in
                                                connectedUserRow(user: user)
                                            }
                                        } header: {
                                            sectionHeader("Poradcovia", icon: "person.text.rectangle", color: .indigo)
                                        }
                                    }
                                    if showsGroups {
                                        Section {
                                            ForEach(filteredGroups) { g in
                                                GroupRow(group: g) { openedGroupId = g.id }
                                            }
                                            if filteredGroups.isEmpty {
                                                Text(searchText.isEmpty
                                                     ? "Zatiaľ žiadne skupiny."
                                                     : "Žiadna skupina nezodpovedá hľadaniu.")
                                                    .font(.footnote)
                                                    .foregroundStyle(.secondary)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .padding(.horizontal)
                                            }
                                        } header: {
                                            groupsSectionHeader
                                        }
                                    }
                                    if showsClients {
                                        Section {
                                            ForEach(filteredClients) { c in
                                                clientRow(client: c)
                                            }
                                            ForEach(connectedClients) { user in
                                                connectedUserRow(user: user)
                                            }
                                        } header: {
                                            sectionHeader("Moji klienti", icon: "person.fill", color: .green)
                                        }
                                    }
                                }
                                .padding(.horizontal)
                                .padding(.top, 10)
                            }
                            .refreshable { await reloadPeople(force: true) }
                        }
                    }
                }

                // Floating "Návrat k hovoru"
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
                        .padding(.bottom, 22)
                        .padding(.horizontal, 16)
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .animation(.easeInOut, value: callController.calling || callController.callActive)
                }

                if isWaitingToOpenChat {
                    VStack {
                        HStack(spacing: 10) {
                            ProgressView().progressViewStyle(.circular)
                            Text("Otváram chat…")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                        .shadow(radius: 6)
                        .padding(.top, 12)
                        Spacer()
                    }
                    .transition(.opacity)
                    .animation(.easeInOut, value: isWaitingToOpenChat)
                }
            }
            .onAppear {
                clientsLoaded = false
                fetchClients()
                fetchConnectedUsers()

                if auth.isLoggedIn {
                    isUserReady = true
                    consumePendingChat()
                }
            }
            .task {
                await fetchMyProfileFromFrappe()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("authUserReady"))) { _ in
                isUserReady = true
                consumePendingChat()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                consumePendingChat()
                // Vo Frappe mohol medzitým pribudnúť nový klient či poradca.
                Task { await reloadPeople() }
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
                let isChattingWithSender = showChat && (normalizedId(chatClientId) == normalizedId(msg.from))
                if !isChattingWithSender {
                    incrementUnread(for: msg.from)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("openChatWithUserId"))) { notification in
                if let senderId = notification.object as? String {
                    let target = normalizedId(senderId)
                    let current = normalizedId(chatClientId)
                    if showChat && target == current { return }
                    pendingChatUserId = senderId
                    processPendingChatIfReady()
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
                if let clientId = chatClientId {
                    NavigationView {
                        ChatView(
                            myUserId: user.email,
                            otherUserId: clientId,
                            peerName: chatClientName,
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
                                    clearUnread(for: clientId)
                                    chatClientId = nil
                                }
                            }
                        }
                        .onAppear {
                            clearUnread(for: clientId)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Connected User Row

    @ViewBuilder
    /// Nadpis sekcie v zozname (rovnaký vzhľad pre klientov, poradcov aj skupiny).
    /// Hlavička sekcie Skupiny — na rozdiel od ostatných nesie aj tlačidlo
    /// na založenie novej skupiny (predtým bolo hore v menu).
    private var groupsSectionHeader: some View {
        HStack {
            Image(systemName: "person.3.fill").foregroundColor(.purple)
            Text("Skupiny").font(.headline).foregroundColor(.primary)
            Spacer()
            Button {
                showGroupCreator = true
            } label: {
                Label("Nová skupina", systemImage: "plus.circle.fill")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 5)
    }

    private func sectionHeader(_ title: String, icon: String, color: Color) -> some View {
        HStack {
            Image(systemName: icon).foregroundColor(color)
            Text(title).font(.headline).foregroundColor(.primary)
            Spacer()
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 5)
    }

    /// E-maily klientov zo sekcie „Moji klienti" — na odstránenie duplicít.
    private var myClientEmails: Set<String> {
        Set(clients.compactMap { $0.id?.lowercased() })
    }

    /// Počet do odznaku pri filtri „Klienti" (bez opakovaných).
    private var clientCount: Int {
        var emails = myClientEmails
        for u in connectedUsers where u.type != "advisor" {
            emails.insert(u.email.lowercased())
        }
        return emails.count
    }

    /// Počet do odznaku pri filtri „Poradcovia".
    private var advisorCount: Int {
        connectedUsers.filter { $0.type == "advisor" }.count
    }

    /// Hláška, keď vo zvolenej kategórii nič nie je.
    private var emptyListText: String {
        if !searchText.isEmpty { return "Hľadaniu nič nezodpovedá: \(searchText)" }
        switch listFilter {
        case .all: return "Žiadni klienti ani poradcovia na zobrazenie."
        case .clients: return "Zatiaľ nemáte žiadnych klientov."
        case .advisors: return "Nemáte priradených žiadnych poradcov."
        case .groups: return "Zatiaľ nemáte žiadne skupiny."
        }
    }

    private func connectedUserRow(user: ConnectedUser) -> some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(user.type == "advisor" ? Color.blue.opacity(0.15) : Color.gray.opacity(0.15))
                    .frame(width: 52, height: 52)
                if user.type == "advisor" {
                    Image(systemName: "person.badge.shield.checkmark.fill")
                        .font(.title3).foregroundColor(.blue)
                } else {
                    Text(user.name.prefix(1).uppercased())
                        .font(.title2).bold().foregroundColor(.primary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(user.name).font(.headline).lineLimit(2)
                Text(user.type == "advisor" ? "Poradca" : "Klient")
                    .font(.caption2).fontWeight(.semibold)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(user.type == "advisor" ? Color.blue.opacity(0.2) : Color.gray.opacity(0.2))
                    .foregroundColor(user.type == "advisor" ? .blue : .secondary)
                    .cornerRadius(6).fixedSize()

                Text(user.email)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)

                Text(user.has_voip ? "Dostupný" : "Nedostupný")
                    .font(.caption2)
                    .foregroundColor(user.has_voip ? .green : .red)
            }

            Spacer()

            // Chat button
            Button {
                clearUnread(for: user.email)
                chatClientId = user.email
                chatClientName = user.name
                showChat = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "message.fill")
                        .foregroundColor(.white)
                        .font(.system(size: 14, weight: .bold))
                        .padding(12).background(Color.blue).clipShape(Circle())

                    if let count = unreadCounts[normalizedId(user.email)], count > 0 {
                        Text("\(count)").font(.caption2).bold()
                            .foregroundColor(.white)
                            .frame(width: 18, height: 18)
                            .background(Color.red).clipShape(Circle())
                            .offset(x: 5, y: -5)
                    }
                }
            }

            // 🔥 Call button — len volá CallController
            Button {
                MissedCallStore.clear(for: user.email)
                Task {
                    await callController.startOutgoingCall(
                        toUserId: user.email,
                        peerName: user.name
                    )
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "phone.fill")
                        .foregroundColor(.white)
                        .font(.system(size: 14, weight: .bold))
                        .padding(12).background(whatsappGreen).clipShape(Circle())

                    if let missed = missedCallCounts[normalizedId(user.email)], missed > 0 {
                        Text("\(missed)").font(.caption2).bold()
                            .foregroundColor(.white)
                            .frame(width: 18, height: 18)
                            .background(Color.red).clipShape(Circle())
                            .offset(x: 5, y: -5)
                    }
                }
            }
            .disabled(!user.has_voip || callController.calling || callController.callActive)
            .opacity(!user.has_voip ? 0.4 : 1.0)
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(.secondarySystemBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(user.type == "advisor" ? Color.blue.opacity(0.3) : Color.clear, lineWidth: 1)
                )
        )
    }

    // MARK: - Client Row

    @ViewBuilder
    private func clientRow(client c: AdminClient) -> some View {
        let totalMinutes = c.tokens
            .filter { $0.status == "active" }
            .compactMap { $0.minutesRemaining }
            .reduce(0, +)

        HStack(spacing: 16) {
            ZStack {
                Circle().fill(Color.gray.opacity(0.15)).frame(width: 52, height: 52)
                Text(c.username?.prefix(1).uppercased() ?? "?")
                    .font(.title2).bold().foregroundColor(.primary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(c.username ?? "Neznámy používateľ").font(.headline)
                Text("Minúty: \(totalMinutes)")
                    .font(.caption).foregroundStyle(.secondary)
                if let vt = c.devices.first?.voipToken, !vt.isEmpty {
                    Text("Dostupný").font(.caption2).foregroundColor(.green)
                } else {
                    Text("Nedostupný").font(.caption2).foregroundColor(.red)
                }
            }

            Spacer()

            // Chat button
            Button {
                guard let id = c.id else { return }
                clearUnread(for: id)
                chatClientId = id
                chatClientName = c.username ?? "Klient"
                showChat = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "message.fill")
                        .foregroundColor(.white)
                        .font(.system(size: 14, weight: .bold))
                        .padding(12).background(Color.blue).clipShape(Circle())

                    if let count = unreadCounts[normalizedId(c.id)], count > 0 {
                        Text("\(count)").font(.caption2).bold()
                            .foregroundColor(.white)
                            .frame(width: 18, height: 18)
                            .background(Color.red).clipShape(Circle())
                            .offset(x: 5, y: -5)
                    }
                }
            }

            // 🔥 Call button
            Button {
                guard let id = c.id else { return }
                MissedCallStore.clear(for: id)
                Task {
                    await callController.startOutgoingCall(
                        toUserId: id,
                        peerName: c.username ?? "Klient"
                    )
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "phone.fill")
                        .foregroundColor(.white)
                        .font(.system(size: 14, weight: .bold))
                        .padding(12).background(whatsappGreen).clipShape(Circle())

                    if let missed = missedCallCounts[normalizedId(c.id)], missed > 0 {
                        Text("\(missed)").font(.caption2).bold()
                            .foregroundColor(.white)
                            .frame(width: 18, height: 18)
                            .background(Color.red).clipShape(Circle())
                            .offset(x: 5, y: -5)
                    }
                }
            }
            .disabled(c.devices.first?.voipToken == nil || callController.calling || callController.callActive)
            .opacity(c.devices.first?.voipToken == nil ? 0.4 : 1.0)
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemBackground)))
    }

    // MARK: - Fetch Clients

    private func fetchMyProfileFromFrappe() async {
        guard let url = URL(string: "\(apiBase).me.me") else {
            print("❌ [AdminView] fetchMyProfileFromFrappe: Invalid URL")
            await useFallbackName()
            return
        }
        
        do {
            guard let req = auth.authorizedRequest(url: url) else {
                print("❌ [AdminView] No session")
                await useFallbackName()
                return
            }

            let (data, response) = try await URLSession.shared.data(for: req)
            
            if let httpResponse = response as? HTTPURLResponse {
                print("📡 [AdminView] fetchMyProfileFromFrappe status:", httpResponse.statusCode)
            }
            let rawString = String(data: data, encoding: .utf8) ?? "nil"
            print("📦 [AdminView] fetchMyProfileFromFrappe raw response:", rawString)

            struct MeResponse: Decodable {
                let success: Bool
                let client: UserPayload?
                let advisor: UserPayload?
            }
            struct UserPayload: Decodable {
                let email: String?
                let full_name: String?
            }
            struct FrappeMeWrapper: Decodable {
                let message: MeResponse
            }

            let decoded = try JSONDecoder().decode(FrappeMeWrapper.self, from: data)
            print("🔍 [AdminView] decoded.message.success:", decoded.message.success)
            
            if decoded.message.success {
                // Try advisor first, then client
                if let fullName = decoded.message.advisor?.full_name, !fullName.isEmpty {
                    print("✅ [AdminView] Got advisor name:", fullName)
                    await MainActor.run { self.frappeDisplayName = fullName }
                    return
                } else if let fullName = decoded.message.client?.full_name, !fullName.isEmpty {
                    print("✅ [AdminView] Got client name:", fullName)
                    await MainActor.run { self.frappeDisplayName = fullName }
                    return
                }
            }
            
            // If we got here, no name found
            print("⚠️ [AdminView] No full_name in response")
            await useFallbackName()
            
        } catch {
            print("❌ [AdminView] fetchMyProfileFromFrappe error:", error)
            await useFallbackName()
        }
    }
    
    private func useFallbackName() async {
        print("⚠️ [AdminView] Using email as display name fallback")
        let email = user.email
        // Vezmi časť pred @
        let namePart = email.components(separatedBy: "@").first ?? email

        // Odstráň číslice a body, rozdeľ na slová
        let cleanedName = namePart
            .components(separatedBy: CharacterSet.decimalDigits.union(CharacterSet(charactersIn: ".")))
            .filter { !$0.isEmpty }
            .map { $0.capitalized }
            .joined(separator: " ")

        let finalName = cleanedName.isEmpty ? "Používateľ" : cleanedName

        await MainActor.run {
            self.frappeDisplayName = finalName
        }
        print("📧 [AdminView] Display name set to:", finalName)
    }

    /// Znovu natiahne ľudí z Frappe. Volá sa pri návrate do appky a pri
    /// potiahnutí zoznamu nadol — inak by sa klient priradený vo Frappe
    /// v appke neobjavil, kým sa obrazovka nenačíta odznova.
    @MainActor
    private func reloadPeople(force: Bool = false) async {
        if !force, Date().timeIntervalSince(lastPeopleRefresh) < 5 { return }
        lastPeopleRefresh = Date()
        AppLog.info("LUDIA-REFRESH", ["kto": "poradca", "sposob": force ? "potiahnutie" : "návrat do appky"])
        fetchClients(silent: true)
        fetchConnectedUsers()
        await groupStore.refresh()
    }

    private func fetchClients(silent: Bool = false) {
        guard let url = URL(string: "\(apiBase).admin.list_clients") else {
            AppLog.error("LUDIA-URL", ["endpoint": "admin.list_clients"])
            return
        }
        // Tiché obnovenie beží na pozadí — bez preblikávania načítavania
        // a bez zhodenia už zobrazeného zoznamu, keď zlyhá sieť.
        if !silent {
            clientsLoaded = false
            isLoading = true
            errorMessage = nil
        }

        Task {
            guard let req = auth.authorizedRequest(url: url) else {
                await MainActor.run {
                    self.errorMessage = "Chyba autentifikácie"
                    self.isLoading = false
                    self.clientsLoaded = true
                }
                return
            }

            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                let decoded = try JSONDecoder().decode(RootResponse.self, from: data)

                await MainActor.run {
                    let adminId = user.email
                    self.clients = decoded.message.clients.filter { $0.id != adminId }
                    self.isLoading = false
                    self.clientsLoaded = true
                    ContactsStore.shared.merge(self.clients.compactMap { c in
                        guard let id = c.id else { return nil }
                        return CallContact(
                            id: id,
                            name: c.username ?? id,
                            hasVoip: !(c.devices.first?.voipToken ?? "").isEmpty
                        )
                    })
                    processPendingChatIfReady()
                }
            } catch {
                AppLog.error("LUDIA-CHYBA", ["endpoint": "admin.list_clients",
                                             "tiche": silent ? "ano" : "nie",
                                             "chyba": error.localizedDescription])
                await MainActor.run {
                    if !silent { self.errorMessage = "Chyba načítania" }
                    self.isLoading = false
                    self.clientsLoaded = true
                }
            }
        }
    }

    private func fetchConnectedUsers() {
        guard let url = URL(string: "\(apiBase).auth.get_my_connected_users") else { return }

        Task {
            guard let req = auth.authorizedRequest(url: url) else { return }

            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                let decoded = try JSONDecoder().decode(ConnectedUsersRootResponse.self, from: data)
                await MainActor.run {
                    let adminId = user.email
                    self.connectedUsers = decoded.message.users.filter { $0.email != adminId }
                    ContactsStore.shared.merge(self.connectedUsers.map {
                        CallContact(id: $0.email, name: $0.name, hasVoip: $0.has_voip)
                    })
                }
            } catch {
                AppLog.error("LUDIA-CHYBA", ["endpoint": "auth.get_my_connected_users",
                                             "chyba": error.localizedDescription])
            }
        }
    }
}
