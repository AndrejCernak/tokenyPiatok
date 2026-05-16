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
}
