import Foundation

/// Diagnostický denník celej appky (hovory, sieť, prihlásenie, chat, súbory).
///
/// Prečo existuje: keď niečo zlyhá, časť dôkazov je na serveri a časť
/// v telefóne. Bez pripojeného Xcode sa tá druhá časť stratí. Tento denník ju
/// uloží do súboru v Documents, takže sa dá otvoriť a odoslať priamo z appky
/// (Nastavenia → Diagnostika → Diagnostický denník).
///
/// Formát riadku je zhodný so signaling serverom:
/// `<čas> <ikona> UDALOSŤ kľúč=hodnota`, takže sa dá vyhľadávať podľa callId
/// rovnako ako v Render logu. Názov udalosti nesie oblasť ako predponu:
/// SIG-* signalizácia, ICE spojenie hovoru, PUSH-* notifikácie,
/// NET-* volania na Frappe, AUTH-* prihlásenie, CHAT-* správy a súbory,
/// LUDIA-* načítanie kontaktov, PIN-* zámok appky.
enum AppLogLevel: String {
    case info = "•"
    case ok = "✅"
    case warn = "⚠️"
    case error = "❌"
}

final class AppLog {
    static let shared = AppLog()

    /// Koľko riadkov držíme. Starší sa zahadzujú — denník nesmie rásť donekonečna.
    private let maxEntries = 800
    private let queue = DispatchQueue(label: "AppLog.state")
    private var entries: [String] = []
    private let fileURL: URL?

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private init() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        fileURL = dir?.appendingPathComponent("call-diagnostics.log")
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let text = String(data: data, encoding: .utf8) {
            entries = Array(text.components(separatedBy: "\n").filter { !$0.isEmpty }.suffix(maxEntries))
        }
    }

    // MARK: - Zápis

    static func info(_ event: String, _ data: [String: Any?] = [:]) { shared.write(.info, event, data) }
    static func ok(_ event: String, _ data: [String: Any?] = [:]) { shared.write(.ok, event, data) }
    static func warn(_ event: String, _ data: [String: Any?] = [:]) { shared.write(.warn, event, data) }
    static func error(_ event: String, _ data: [String: Any?] = [:]) { shared.write(.error, event, data) }

    private func write(_ level: AppLogLevel, _ event: String, _ data: [String: Any?]) {
        let pairs = data
            .compactMap { key, value -> String? in
                // Hodnoty typu String? sa do Any? zabalia, takže „prázdne" pole
                // sem príde ako Optional obalený v Any — rozpoznáme ho po popise.
                guard let value else { return nil }
                let text = String(describing: value)
                return (text.isEmpty || text == "nil") ? nil : "\(key)=\(text)"
            }
            .sorted()
            .joined(separator: " ")

        let line = "\(Self.formatter.string(from: Date())) \(level.rawValue) \(event) \(pairs)"
            .trimmingCharacters(in: .whitespaces)

        print(line)

        queue.async {
            self.entries.append(line)
            if self.entries.count > self.maxEntries {
                self.entries.removeFirst(self.entries.count - self.maxEntries)
            }
            self.persist()
        }
    }

    /// Zápis na disk je zámerne celý súbor naraz: denník je malý (stovky riadkov)
    /// a takto sa nemôže rozsypať pri páde appky uprostred zápisu.
    private func persist() {
        guard let fileURL else { return }
        let text = entries.joined(separator: "\n")
        try? text.data(using: .utf8)?.write(to: fileURL, options: .atomic)
    }

    // MARK: - Čítanie

    /// Celý denník, najnovšie riadky dole.
    var text: String {
        queue.sync { entries.joined(separator: "\n") }
    }

    /// Len riadky týkajúce sa jedného hovoru (na rýchle porovnanie s Render logom).
    func text(forCall callId: String) -> String {
        queue.sync { entries.filter { $0.contains(callId) }.joined(separator: "\n") }
    }

    var isEmpty: Bool { queue.sync { entries.isEmpty } }

    func clear() {
        queue.async {
            self.entries.removeAll()
            self.persist()
        }
    }
}
