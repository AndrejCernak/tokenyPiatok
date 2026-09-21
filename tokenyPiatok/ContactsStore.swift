import Foundation
import Combine

/// Kontakt, ktorému sa dá volať (priradený klient/poradca).
struct CallContact: Identifiable, Equatable {
    let id: String      // email
    let name: String
    let hasVoip: Bool
}

/// Zdieľaný zoznam kontaktov prihláseného používateľa.
/// Plnia ho AdminView/ClientView pri načítaní zoznamov; číta ho CallScreen
/// (pridanie účastníka do hovoru) a konferenčný výber.
@MainActor
final class ContactsStore: ObservableObject {
    static let shared = ContactsStore()

    @Published private(set) var contacts: [CallContact] = []

    private init() {}

    /// Zlúči nové kontakty s existujúcimi (podľa emailu, nové prepíšu staré).
    func merge(_ newContacts: [CallContact]) {
        var byId = Dictionary(uniqueKeysWithValues: contacts.map { ($0.id, $0) })
        for c in newContacts {
            byId[c.id] = c
        }
        contacts = byId.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func clear() {
        contacts = []
    }
}

// MARK: - Výber účastníkov konferencie (pred hovorom)

import SwiftUI

struct ConferencePickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ContactsStore.shared

    @State private var selected: Set<String> = []

    /// Zavolá sa so zoznamom vybraných (id, meno) po klepnutí na Zavolať.
    let onStart: ([(id: String, name: String)]) -> Void

    private let maxCallees = 4

    var body: some View {
        NavigationView {
            List {
                Section {
                    ForEach(store.contacts.filter { $0.hasVoip }) { contact in
                        Button {
                            toggle(contact.id)
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(Color.blue.opacity(0.12))
                                        .frame(width: 40, height: 40)
                                    Text(String(contact.name.prefix(1)).uppercased())
                                        .font(.headline)
                                        .foregroundColor(.blue)
                                }
                                Text(contact.name)
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: selected.contains(contact.id)
                                      ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundColor(selected.contains(contact.id) ? .green : .secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Vyberte až \(maxCallees) ľudí. Zobrazujú sa len dostupní používatelia.")
                }
            }
            .navigationTitle("Konferenčný hovor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Zrušiť") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        // Odovzdáme výber a len zatvoríme — hovor spúšťa rodič
                        // až keď je toto okno naozaj zavreté.
                        onStart(store.contacts
                            .filter { selected.contains($0.id) }
                            .map { (id: $0.id, name: $0.name) })
                        dismiss()
                    } label: {
                        Label("Zavolať (\(selected.count))", systemImage: "phone.fill")
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }

    private func toggle(_ id: String) {
        if selected.contains(id) {
            selected.remove(id)
        } else if selected.count < maxCallees {
            selected.insert(id)
        }
    }
}
