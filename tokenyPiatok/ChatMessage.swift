import Foundation

enum ChatMessageKind: String, Codable {
    case text
    case file
}

struct ChatMessage: Identifiable, Codable {
    let id: String            // messageId
    let from: String
    let to: String
    var content: String       // 🔄 Changed to var for editing
    let timestamp: Date
    let isMine: Bool
    let kind: ChatMessageKind
    let filename: String?
    var isEdited: Bool = false // ✅ NEW: Track if message was edited
    var isDeleted: Bool = false // ✅ NEW: Track if message was deleted
    var reactions: [String: String] = [:] // ✅ NEW: userId -> emoji
    /// Skupinová správa — id skupiny, do ktorej patrí (1:1 chat má nil).
    var groupId: String? = nil
    /// Meno odosielateľa, aby sa v skupine dalo zobraziť pri bubline.
    var senderName: String? = nil
}

/// Identifikátor konverzácie v lokálnej histórii.
/// 1:1 = dvojica e-mailov, skupina = jej id.
enum ConversationId {
    static func direct(_ a: String, _ b: String) -> String {
        let ids = [a, b].sorted()
        return "chat-\(ids[0])-\(ids[1])"
    }
    static func group(_ groupId: String) -> String {
        "group-\(groupId)"
    }
}
