import Foundation
import Combine

/// Skupinová konverzácia. Vzniká pri konferenčnom hovore a zostáva v appke —
/// dá sa v nej písať, premenovať ju, pridať člena, odísť z nej aj z nej zavolať.
struct ChatGroup: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var members: [Member]

    struct Member: Codable, Equatable, Identifiable {
        let email: String
        let name: String
        var id: String { email }
    }

    /// Ostatní členovia (bez seba) — komu sa posielajú správy.
    func others(excluding me: String) -> [Member] {
        members.filter { $0.email.caseInsensitiveCompare(me) != .orderedSame }
    }
}

/// Zdroj pravdy o skupinách prihláseného používateľa.
@MainActor
final class GroupStore: ObservableObject {
    static let shared = GroupStore()

    @Published private(set) var groups: [ChatGroup] = []
    @Published private(set) var isLoading = false

    private init() {
        // Zmena skupiny u ktoréhokoľvek člena → hneď si stiahni aktuálny stav.
        SignalingClient.shared.onGroupChanged = { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    func group(id: String) -> ChatGroup? {
        groups.first { $0.id == id }
    }

    /// Skupina s presne týmto zložením členov (bez volania servera) — používa sa
    /// v hovore, aby hlavička ukázala názov skupiny, ak konferencia zodpovedá
    /// existujúcej skupine.
    func localGroup(members emails: Set<String>) -> ChatGroup? {
        let wanted = Set(emails.map { $0.lowercased() })
        return groups.first { g in
            Set(g.members.map { $0.email.lowercased() }) == wanted
        }
    }

    // MARK: - Načítanie

    func refresh() async {
        guard AuthManager.shared.isLoggedIn else { return }
        isLoading = true
        defer { isLoading = false }
        guard let list: [ChatGroup] = await request("group.my_groups", method: "GET", body: nil, key: "groups") else { return }
        groups = list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Nájde alebo založí skupinu pre danú zostavu ľudí (rovnakí ľudia = tá istá skupina).
    @discardableResult
    func ensure(memberEmails: [String], callId: String? = nil) async -> ChatGroup? {
        var body: [String: Any] = ["members": memberEmails]
        if let callId { body["callId"] = callId }
        guard let group: ChatGroup = await request(
            "group.ensure", method: "POST", body: body, key: "group"
        ) else { return nil }
        upsert(group)
        return group
    }

    @discardableResult
    func rename(groupId: String, to name: String) async -> Bool {
        guard let group: ChatGroup = await request(
            "group.rename", method: "POST", body: ["groupId": groupId, "name": name], key: "group"
        ) else { return false }
        upsert(group)
        notifyMembers(of: group)
        return true
    }

    /// Vráti chybovú hlášku, ak sa pridanie nepodarilo.
    func addMember(groupId: String, email: String) async -> String? {
        let (group, error): (ChatGroup?, String?) = await requestWithError(
            "group.add_member", body: ["groupId": groupId, "email": email], key: "group"
        )
        if let group {
            upsert(group)
            notifyMembers(of: group)
        }
        return error
    }

    func leave(groupId: String) async {
        // Zoznam členov si zapamätaj PRED odchodom — po ňom už v skupine nie sme
        // a nemali by sme komu poslať oznam.
        let membersBefore = group(id: groupId)?.members.map { $0.email } ?? []
        _ = await requestRaw("group.leave", method: "POST", body: ["groupId": groupId])
        groups.removeAll { $0.id == groupId }
        if !membersBefore.isEmpty {
            SignalingClient.shared.sendGroupChanged(groupId: groupId, members: membersBefore)
        }
    }

    /// Pošle ostatným členom oznam, že sa skupina zmenila.
    private func notifyMembers(of group: ChatGroup) {
        SignalingClient.shared.sendGroupChanged(
            groupId: group.id,
            members: group.members.map { $0.email }
        )
    }

    private func upsert(_ group: ChatGroup) {
        if let idx = groups.firstIndex(where: { $0.id == group.id }) {
            groups[idx] = group
        } else {
            groups.append(group)
        }
        groups.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Sieť

    private func requestRaw(_ path: String, method: String, body: [String: Any]?) async -> [String: Any]? {
        guard let url = URL(string: "\(AppConfig.apiBase).\(path)"),
              var req = AuthManager.shared.authorizedRequest(url: url, method: method) else { return nil }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body {
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return json?["message"] as? [String: Any]
        } catch {
            AppLog.error("SKUPINY-CHYBA", ["endpoint": path, "chyba": error.localizedDescription])
            return nil
        }
    }

    private func request<T: Decodable>(_ path: String, method: String, body: [String: Any]?, key: String) async -> T? {
        guard let message = await requestRaw(path, method: method, body: body),
              let value = message[key],
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func requestWithError(_ path: String, body: [String: Any], key: String) async -> (ChatGroup?, String?) {
        guard let message = await requestRaw(path, method: "POST", body: body) else {
            return (nil, "Server je nedostupný")
        }
        if let success = message["success"] as? Bool, !success {
            return (nil, (message["error"] as? String) ?? "Nepodarilo sa")
        }
        guard let value = message[key],
              let data = try? JSONSerialization.data(withJSONObject: value),
              let group = try? JSONDecoder().decode(ChatGroup.self, from: data) else {
            return (nil, nil)
        }
        return (group, nil)
    }
}

/// Pomocník na prezentáciu skupinového chatu cez `.sheet(item:)`.
struct OpenGroup: Identifiable {
    let id: String
}

// MARK: - Riadok skupiny v zozname

import SwiftUI

struct GroupRow: View {
    let group: ChatGroup
    let onOpen: () -> Void

    @AppStorage(GroupUnreadStore.storageKey) private var unreadData: Data = Data()

    private var unread: Int {
        ((try? JSONDecoder().decode([String: Int].self, from: unreadData)) ?? [:])[group.id] ?? 0
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Color.purple.opacity(0.15))
                        .frame(width: 52, height: 52)
                    Image(systemName: "person.3.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.purple)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(group.name)
                        .font(.headline)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text("\(group.members.count) účastníkov")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                ZStack(alignment: .topTrailing) {
                    Image(systemName: "message.fill")
                        .foregroundColor(.white)
                        .font(.system(size: 14, weight: .bold))
                        .padding(12)
                        .background(Color.purple)
                        .clipShape(Circle())

                    if unread > 0 {
                        Text("\(unread)")
                            .font(.caption2).bold()
                            .foregroundColor(.white)
                            .frame(width: 18, height: 18)
                            .background(Color.red).clipShape(Circle())
                            .offset(x: 5, y: -5)
                    }
                }
            }
            .padding()
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemBackground)))
        }
    }
}

// MARK: - Vytvorenie skupiny (bez hovoru)

/// Výber ľudí pre novú skupinu. Skupina vznikne hneď a dá sa v nej písať —
/// na rozdiel od konferencie nikomu nezazvoní.
struct GroupCreatorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var contacts = ContactsStore.shared

    @State private var selected: Set<String> = []
    @State private var name = ""
    @State private var isCreating = false

    /// Zavolá sa s id hotovej skupiny.
    let onCreated: (String) -> Void

    /// Skupina má zmysel od troch ľudí (ja + dvaja) — na dvoch je bežný chat.
    private var canCreate: Bool { selected.count >= 2 && !isCreating }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Napr. Rodina Novákovci", text: $name)
                } header: {
                    Text("Názov skupiny")
                } footer: {
                    Text("Nepovinné — ak ho nevyplníš, skupina sa pomenuje podľa mien členov.")
                }

                Section {
                    if contacts.contacts.isEmpty {
                        Text("Zatiaľ nemáš žiadne kontakty")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(contacts.contacts) { contact in
                            Button {
                                if selected.contains(contact.id) {
                                    selected.remove(contact.id)
                                } else {
                                    selected.insert(contact.id)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    ZStack {
                                        Circle()
                                            .fill(Color.purple.opacity(0.12))
                                            .frame(width: 38, height: 38)
                                        Text(String(contact.name.prefix(1)).uppercased())
                                            .font(.headline)
                                            .foregroundColor(.purple)
                                    }
                                    Text(contact.name).foregroundColor(.primary)
                                    Spacer()
                                    Image(systemName: selected.contains(contact.id)
                                          ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundColor(selected.contains(contact.id) ? .purple : .secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Členovia")
                } footer: {
                    Text(selected.count < 2
                         ? "Vyber aspoň dvoch ľudí — na konverzáciu vo dvojici slúži bežný chat."
                         : "Vybraných: \(selected.count) + ty")
                }
            }
            .navigationTitle("Nová skupina")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Zrušiť") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Vytvoriť") { create() }
                        .disabled(!canCreate)
                }
            }
            .overlay {
                if isCreating {
                    ProgressView("Vytváram…")
                        .padding(20)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }

    private func create() {
        isCreating = true
        let members = Array(selected)
        let wantedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { isCreating = false }
            guard let group = await GroupStore.shared.ensure(memberEmails: members) else { return }
            if !wantedName.isEmpty, wantedName != group.name {
                await GroupStore.shared.rename(groupId: group.id, to: wantedName)
            }
            dismiss()
            onCreated(group.id)
        }
    }
}


// MARK: - Filter hlavného zoznamu

/// Kategórie v hlavnom zozname. Klient nevidí „Klienti" — jeho zoznam ich neobsahuje.
enum MainListFilter: String, CaseIterable, Identifiable {
    case all = "Všetko"
    case clients = "Klienti"
    case advisors = "Poradcovia"
    case groups = "Skupiny"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .clients: return "person.fill"
        case .advisors: return "person.text.rectangle"
        case .groups: return "person.3.fill"
        }
    }

    var tint: Color {
        switch self {
        case .all: return .blue
        case .clients: return .green
        case .advisors: return .indigo
        case .groups: return .purple
        }
    }

    /// Má sa daná sekcia zobraziť pri tomto filtri?
    func shows(_ section: MainListFilter) -> Bool { self == .all || self == section }
}

/// Vodorovný pás filtrov nad zoznamom.
struct FilterChipsBar: View {
    let options: [MainListFilter]
    /// Počty vedľa názvu (napr. „Skupiny 3"). Chýbajúci počet sa nezobrazí.
    var counts: [MainListFilter: Int] = [:]
    @Binding var selection: MainListFilter

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(options) { option in
                    chip(option)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func chip(_ option: MainListFilter) -> some View {
        let isOn = selection == option
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) { selection = option }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: option.icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(option.rawValue)
                    .font(.system(size: 14, weight: .semibold))
                if let n = counts[option], n > 0 {
                    Text("\(n)")
                        .font(.system(size: 12, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(isOn ? Color.white.opacity(0.25)
                                                : option.tint.opacity(0.15))
                        )
                }
            }
            .foregroundStyle(isOn ? Color.white : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                Capsule().fill(isOn ? option.tint : Color(.secondarySystemBackground))
            )
            .overlay(
                Capsule().stroke(isOn ? Color.clear : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}
