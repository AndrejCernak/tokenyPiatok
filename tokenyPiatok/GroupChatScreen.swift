import SwiftUI

/// Skupinová konverzácia — chat + správa skupiny (premenovanie, pridanie člena,
/// odchod) a možnosť rozzvoniť všetkých členov naraz.
struct GroupChatScreen: View {
    let myUserId: String
    let groupId: String

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = GroupStore.shared
    @ObservedObject private var callController = CallController.shared

    @State private var showMembers = false
    @State private var showRename = false
    @State private var showAddMember = false
    @State private var showLeaveConfirm = false
    @State private var newName = ""
    @State private var errorText: String?

    private var group: ChatGroup? { store.group(id: groupId) }

    var body: some View {
        Group {
            if let group {
                ChatView(
                    myUserId: myUserId,
                    group: group,
                    callActive: callController.isInCall,
                    onReturnToCall: { callController.showCallScreen = true }
                )
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Zavrieť") { dismiss() }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        HStack(spacing: 14) {
                            Button {
                                startGroupCall(group)
                            } label: {
                                Image(systemName: "phone.fill")
                            }
                            .disabled(callController.isInCall)

                            Menu {
                                Button {
                                    showMembers = true
                                } label: {
                                    Label("Členovia (\(group.members.count))", systemImage: "person.2")
                                }
                                Button {
                                    newName = group.name
                                    showRename = true
                                } label: {
                                    Label("Premenovať skupinu", systemImage: "pencil")
                                }
                                Button {
                                    showAddMember = true
                                } label: {
                                    Label("Pridať člena", systemImage: "person.badge.plus")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    showLeaveConfirm = true
                                } label: {
                                    Label("Opustiť skupinu", systemImage: "rectangle.portrait.and.arrow.right")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "person.2.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Skupina už nie je dostupná")
                        .foregroundStyle(.secondary)
                    Button("Zavrieť") { dismiss() }
                        .padding(.top, 6)
                }
            }
        }
        .sheet(isPresented: $showMembers) {
            if let group { GroupMembersSheet(group: group, myUserId: myUserId) }
        }
        .sheet(isPresented: $showAddMember) {
            if let group {
                AddGroupMemberSheet(group: group) { email in
                    Task {
                        if let err = await store.addMember(groupId: group.id, email: email) {
                            errorText = err
                        }
                    }
                }
            }
        }
        .alert("Premenovať skupinu", isPresented: $showRename) {
            TextField("Názov skupiny", text: $newName)
            Button("Zrušiť", role: .cancel) {}
            Button("Uložiť") {
                let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                Task { await store.rename(groupId: groupId, to: trimmed) }
            }
        }
        .alert("Opustiť skupinu?", isPresented: $showLeaveConfirm) {
            Button("Zrušiť", role: .cancel) {}
            Button("Opustiť", role: .destructive) {
                Task {
                    await store.leave(groupId: groupId)
                    dismiss()
                }
            }
        } message: {
            Text("Prestanete dostávať správy z tejto skupiny.")
        }
        .alert("Nepodarilo sa", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("OK", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    private func startGroupCall(_ group: ChatGroup) {
        // Konferencia zvládne 4 volaných + mňa.
        let callees = group.others(excluding: myUserId).prefix(4).map {
            (id: $0.email, name: $0.name)
        }
        guard !callees.isEmpty else { return }
        dismiss()
        Task { await callController.startConferenceCall(callees: Array(callees)) }
    }
}

// MARK: - Zoznam členov

struct GroupMembersSheet: View {
    let group: ChatGroup
    let myUserId: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List(group.members) { member in
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color.blue.opacity(0.12))
                            .frame(width: 38, height: 38)
                        Text(String(member.name.prefix(1)).uppercased())
                            .font(.headline)
                            .foregroundColor(.blue)
                    }
                    Text(member.name)
                    if member.email.caseInsensitiveCompare(myUserId) == .orderedSame {
                        Text("ja")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .navigationTitle("Členovia")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Hotovo") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Pridanie člena

struct AddGroupMemberSheet: View {
    let group: ChatGroup
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var contacts = ContactsStore.shared

    private var available: [CallContact] {
        let inGroup = Set(group.members.map { $0.email.lowercased() })
        return contacts.contacts.filter { !inGroup.contains($0.id.lowercased()) }
    }

    var body: some View {
        NavigationView {
            Group {
                if available.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.badge.xmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("Nikoho ďalšieho nemožno pridať")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    List(available) { contact in
                        Button {
                            let email = contact.id
                            dismiss()
                            onPick(email)
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(Color.blue.opacity(0.12))
                                        .frame(width: 38, height: 38)
                                    Text(String(contact.name.prefix(1)).uppercased())
                                        .font(.headline)
                                        .foregroundColor(.blue)
                                }
                                Text(contact.name).foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "plus.circle.fill").foregroundColor(.green)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Pridať člena")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Zrušiť") { dismiss() }
                }
            }
        }
    }
}
