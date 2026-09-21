import SwiftUI

/// Obrazovka, ktorá sa otvorí po zdieľaní súboru z inej aplikácie:
/// ukáže, čo sa ide poslať, a nechá vybrať príjemcu.
struct ShareInboxSheet: View {
    let items: [ShareInboxItem]
    let user: AuthUser
    /// Zavolá sa po odoslaní aj po zrušení — nadradený pohľad si vyčistí stav.
    let onFinish: () -> Void

    @ObservedObject private var groupStore = GroupStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var people: [Recipient] = []
    @State private var isLoading = true
    @State private var sendingTo: String?
    @State private var errorText: String?

    private struct Recipient: Identifiable, Equatable {
        let id: String      // e-mail
        let name: String
        let isAdvisor: Bool
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("Načítavam kontakty…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if people.isEmpty && groupStore.groups.isEmpty {
                    ContentUnavailableView(
                        "Nemáte komu poslať",
                        systemImage: "person.slash",
                        description: Text("Zatiaľ nemáte žiadne kontakty ani skupiny.")
                    )
                } else {
                    recipientList
                }
            }
            .navigationTitle(items.count == 1 ? "Poslať súbor" : "Poslať \(items.count) súbory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Zrušiť") {
                        ShareInbox.clear()
                        onFinish()
                        dismiss()
                    }
                    .disabled(sendingTo != nil)
                }
            }
            .safeAreaInset(edge: .top) { attachmentStrip }
            .overlay { if sendingTo != nil { sendingOverlay } }
            .alert("Nepodarilo sa odoslať", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("OK", role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
        }
        .task { await loadRecipients() }
    }

    // MARK: - Časti

    /// Čo sa ide poslať — nech je hneď jasné, o aké súbory ide.
    private var attachmentStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items) { item in
                HStack(spacing: 8) {
                    Image(systemName: icon(for: item.name))
                        .foregroundStyle(.green)
                    Text(item.name)
                        .font(.footnote)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private var recipientList: some View {
        List {
            if !groupStore.groups.isEmpty {
                Section("Skupiny") {
                    ForEach(groupStore.groups) { group in
                        row(name: group.name,
                            detail: "\(group.members.count) členov",
                            icon: "person.3.fill",
                            tint: .purple) {
                            send(to: group.id, group: group)
                        }
                    }
                }
            }

            let advisors = people.filter { $0.isAdvisor }
            if !advisors.isEmpty {
                Section("Poradcovia") {
                    ForEach(advisors) { p in
                        row(name: p.name, detail: p.id, icon: "person.text.rectangle", tint: .indigo) {
                            send(to: p.id, group: nil)
                        }
                    }
                }
            }

            let clients = people.filter { !$0.isAdvisor }
            if !clients.isEmpty {
                Section("Klienti") {
                    ForEach(clients) { p in
                        row(name: p.name, detail: p.id, icon: "person.fill", tint: .green) {
                            send(to: p.id, group: nil)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func row(name: String, detail: String, icon: String, tint: Color,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(.primary)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Image(systemName: "paperplane.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(sendingTo != nil)
    }

    private var sendingOverlay: some View {
        ZStack {
            Color.black.opacity(0.2).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                Text("Odosielam…").font(.subheadline).fontWeight(.semibold)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func icon(for filename: String) -> String {
        switch (filename as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "gif": return "photo"
        case "mov", "mp4", "m4v": return "video"
        case "pdf": return "doc.richtext"
        default: return "doc.fill"
        }
    }

    // MARK: - Kontakty

    private func loadRecipients() async {
        defer { isLoading = false }

        // Poradca vidí klientov aj ostatných poradcov, klient len svojich poradcov.
        let path = user.isAdvisor ? "auth.get_my_connected_users" : "auth.get_my_advisors"
        guard let url = URL(string: "\(AppConfig.apiBase).\(path)"),
              let request = AuthManager.shared.authorizedRequest(url: url) else { return }

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            if user.isAdvisor {
                let root = try JSONDecoder().decode(ConnectedUsersRootResponse.self, from: data)
                people = root.message.users.map {
                    Recipient(id: $0.email, name: $0.name, isAdvisor: $0.type == "advisor")
                }
            } else {
                let root = try JSONDecoder().decode(FrappeResponse.self, from: data)
                people = root.message.advisors.map {
                    Recipient(id: $0.email, name: $0.name, isAdvisor: true)
                }
            }
        } catch {
            print("❌ [ShareInboxSheet] kontakty: \(error)")
        }

        if groupStore.groups.isEmpty {
            await groupStore.refresh()
        }
    }

    // MARK: - Odoslanie

    private func send(to recipientId: String, group: ChatGroup?) {
        guard sendingTo == nil else { return }
        sendingTo = recipientId

        // Kópie spravíme skôr, než zdieľané úložisko vyprázdnime — odosielanie
        // beží na pozadí a čítalo by zo súborov, ktoré už neexistujú.
        let copies = items.compactMap { ShareInbox.makeLocalCopy(of: $0) }
        guard !copies.isEmpty else {
            sendingTo = nil
            errorText = "Súbory sa nepodarilo načítať."
            return
        }

        let vm = group.map { ChatViewModel(myUserId: user.email, group: $0) }
            ?? ChatViewModel(myUserId: user.email, otherUserId: recipientId)
        for url in copies {
            vm.sendFile(url)
        }

        ShareInbox.clear()
        onFinish()
        dismiss()
    }
}
