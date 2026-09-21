import Foundation

final class LocalChatStore {
    static let shared = LocalChatStore()
    private init() {}

    private let fm = FileManager.default
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private func fileURL(conversationId: String) throws -> URL {
        let base = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = base.appendingPathComponent("Chats", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("\(conversationId).json")
    }

    func load(conversationId: String) -> [ChatMessage] {
        do {
            let url = try fileURL(conversationId: conversationId)
            guard let data = try? Data(contentsOf: url) else { return [] }
            return (try? decoder.decode([ChatMessage].self, from: data)) ?? []
        } catch {
            print("❌ LocalChatStore load error:", error)
            return []
        }
    }

    func append(_ message: ChatMessage, conversationId: String) {
        var all = load(conversationId: conversationId)
        // Server prehráva nedoručené správy pri každom pripojení do miestnosti
        // (teda aj na začiatku a konci každého hovoru). Bez tejto kontroly by
        // sa tá istá správa v histórii objavila viackrát.
        guard !all.contains(where: { $0.id == message.id }) else { return }
        all.append(message)
        save(all, conversationId: conversationId)
    }
    
    // ✅ NEW: Update an existing message
    func update(_ message: ChatMessage, conversationId: String) {
        var all = load(conversationId: conversationId)
        if let index = all.firstIndex(where: { $0.id == message.id }) {
            all[index] = message
            save(all, conversationId: conversationId)
        }
    }

    func save(_ messages: [ChatMessage], conversationId: String) {
        do {
            let url = try fileURL(conversationId: conversationId)
            let data = try encoder.encode(messages)
            try data.write(to: url, options: [.atomic])
        } catch {
            print("❌ LocalChatStore save error:", error)
        }
    }
}
