import Foundation
import SwiftUI

final class ChatViewModel: ObservableObject {

    // MARK: - Published
    @Published var messages: [ChatMessage] = []
    @Published var inputText: String = ""
    @Published var editingMessageId: String? = nil // ✅ NEW: Track which message is being edited

    // MARK: - Private
    private let signaling = SignalingClient.shared
    private let otherUserId: String
    private let myUserId: String
    private let conversationId: String

    // MARK: - Init
    init(myUserId: String, otherUserId: String) {
        self.myUserId = myUserId
        self.otherUserId = otherUserId

        let sorted = [myUserId, otherUserId].sorted()
        self.conversationId = "chat-\(sorted[0])-\(sorted[1])"

        // load local history
        self.messages = LocalChatStore.shared.load(conversationId: conversationId)

        // realtime messages
        NotificationCenter.default.addObserver(
            forName: .chatMessageReceived,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let self,
                let msg = notification.object as? ChatMessage
            else { return }

            let ids = [msg.from, msg.to].sorted()
            let msgConversationId = "chat-\(ids[0])-\(ids[1])"
            guard msgConversationId == self.conversationId else { return }

            self.messages.append(msg)
        }
        
        // ✅ NEW: Listen for message edits
        NotificationCenter.default.addObserver(
            forName: NSNotification.Name("chatMessageEdited"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let messageId = userInfo["messageId"] as? String,
                  let content = userInfo["content"] as? String,
                  let from = userInfo["from"] as? String,
                  let to = userInfo["to"] as? String
            else { return }
            
            // ✅ FIX: Check if this edit belongs to this conversation
            let ids = [from, to].sorted()
            let msgConversationId = "chat-\(ids[0])-\(ids[1])"
            guard msgConversationId == self.conversationId else { return }
            
            guard let index = self.messages.firstIndex(where: { $0.id == messageId }) else { return }
            
            var updatedMsg = self.messages[index]
            updatedMsg.content = content
            updatedMsg.isEdited = true
            self.messages[index] = updatedMsg
            
            LocalChatStore.shared.update(updatedMsg, conversationId: self.conversationId)
        }
        
        // ✅ NEW: Listen for message deletes
        NotificationCenter.default.addObserver(
            forName: NSNotification.Name("chatMessageDeleted"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let messageId = userInfo["messageId"] as? String,
                  let from = userInfo["from"] as? String,
                  let to = userInfo["to"] as? String
            else { return }
            
            // ✅ FIX: Check if this delete belongs to this conversation
            let ids = [from, to].sorted()
            let msgConversationId = "chat-\(ids[0])-\(ids[1])"
            guard msgConversationId == self.conversationId else { return }
            
            guard let index = self.messages.firstIndex(where: { $0.id == messageId }) else { return }
            
            var deletedMsg = self.messages[index]
            deletedMsg.isDeleted = true
            deletedMsg.content = "Správa bola vymazaná"
            self.messages[index] = deletedMsg
            
            LocalChatStore.shared.update(deletedMsg, conversationId: self.conversationId)
        }
        
        // ✅ NEW: Listen for reactions
        NotificationCenter.default.addObserver(
            forName: NSNotification.Name("chatMessageReaction"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let messageId = userInfo["messageId"] as? String,
                  let from = userInfo["from"] as? String,
                  let to = userInfo["to"] as? String
            else { return }
            
            // ✅ FIX: Check if this reaction belongs to this conversation
            let ids = [from, to].sorted()
            let msgConversationId = "chat-\(ids[0])-\(ids[1])"
            guard msgConversationId == self.conversationId else { return }
            
            guard let index = self.messages.firstIndex(where: { $0.id == messageId }) else { return }
            
            var updatedMsg = self.messages[index]
            
            if let emoji = userInfo["emoji"] as? String, !emoji.isEmpty {
                updatedMsg.reactions[from] = emoji
            } else {
                updatedMsg.reactions.removeValue(forKey: from)
            }
            
            self.messages[index] = updatedMsg
            LocalChatStore.shared.update(updatedMsg, conversationId: self.conversationId)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Reload local history
    func reloadFromLocalStore() {
        let latest = LocalChatStore.shared.load(conversationId: conversationId)
        DispatchQueue.main.async {
            self.messages = latest
        }
    }

    // MARK: - Send TEXT
    func send() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // ✅ EDIT MODE: Update existing message
        if let editId = editingMessageId,
           let index = messages.firstIndex(where: { $0.id == editId }) {
            
            var updatedMsg = messages[index]
            updatedMsg.content = text
            updatedMsg.isEdited = true
            
            messages[index] = updatedMsg
            LocalChatStore.shared.update(updatedMsg, conversationId: conversationId)
            
            signaling.sendChatEdit(
                to: otherUserId,
                messageId: editId,
                newContent: text
            )
            
            inputText = ""
            editingMessageId = nil
            return
        }

        // ✅ NEW MESSAGE: Normal flow
        let messageId = UUID().uuidString

        let local = ChatMessage(
            id: messageId,
            from: myUserId,
            to: otherUserId,
            content: text,
            timestamp: Date(),
            isMine: true,
            kind: .text,
            filename: nil
        )

        messages.append(local)
        LocalChatStore.shared.append(local, conversationId: conversationId)

        signaling.sendChatMessage(
            to: otherUserId,
            content: text,
            messageId: messageId,
            kind: "text",
            filename: nil
        )

        inputText = ""
    }
    
    // ✅ NEW: Start editing a message
    func startEditing(_ message: ChatMessage) {
        guard message.isMine, message.kind == .text, !message.isDeleted else { return }
        editingMessageId = message.id
        inputText = message.content
    }
    
    // ✅ NEW: Cancel editing
    func cancelEditing() {
        editingMessageId = nil
        inputText = ""
    }
    
    // ✅ NEW: Delete message
    func deleteMessage(_ message: ChatMessage) {
        guard message.isMine else { return }
        
        guard let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        
        var deletedMsg = messages[index]
        deletedMsg.isDeleted = true
        deletedMsg.content = "Správa bola vymazaná"
        
        messages[index] = deletedMsg
        LocalChatStore.shared.update(deletedMsg, conversationId: conversationId)
        
        signaling.sendChatDelete(
            to: otherUserId,
            messageId: message.id
        )
    }
    
    // ✅ NEW: Add reaction to message
    func addReaction(_ emoji: String, to message: ChatMessage) {
        guard let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        
        var updatedMsg = messages[index]
        
        // Toggle reaction - if same emoji exists, remove it; otherwise add/update
        if updatedMsg.reactions[myUserId] == emoji {
            updatedMsg.reactions.removeValue(forKey: myUserId)
        } else {
            updatedMsg.reactions[myUserId] = emoji
        }
        
        messages[index] = updatedMsg
        LocalChatStore.shared.update(updatedMsg, conversationId: conversationId)
        
        signaling.sendChatReaction(
            to: otherUserId,
            messageId: message.id,
            emoji: updatedMsg.reactions[myUserId] // nil if removed
        )
    }

    // MARK: - Send FILE
    func sendFile(_ fileURL: URL, needsSecurityScope: Bool = false) {
        Task {
            var didStartAccess = false
            if needsSecurityScope {
                didStartAccess = fileURL.startAccessingSecurityScopedResource()
                if !didStartAccess {
                    print("⚠️ Could not start security scoped access for: \(fileURL.path)")
                }
            }
            defer {
                if didStartAccess {
                    fileURL.stopAccessingSecurityScopedResource()
                }
            }

            do {
                let data = try Data(contentsOf: fileURL)
                let filename = fileURL.lastPathComponent
                let contentType = fileURL.mimeType

                // 1️⃣ request presigned upload URL
                let upload = try await requestUploadURL(
                    filename: filename,
                    contentType: contentType
                )

                try await uploadToS3(
                    uploadUrl: upload.uploadUrl,
                    data: data,
                    contentType: contentType
                )

                let msg = ChatMessage(
                    id: UUID().uuidString,
                    from: myUserId,
                    to: otherUserId,
                    content: upload.key,          // ✅ TU
                    timestamp: Date(),
                    isMine: true,
                    kind: .file,
                    filename: filename
                )

                DispatchQueue.main.async {
                    self.messages.append(msg)
                    LocalChatStore.shared.append(msg, conversationId: self.conversationId)
                }

                signaling.sendChatMessage(
                    to: otherUserId,
                    content: upload.key,          // ✅ AJ TU
                    messageId: msg.id,
                    kind: "file",
                    filename: filename
                )

            } catch {
                print("❌ File send failed:", error)
            }
        }
    }
}

// MARK: - Upload helpers
private extension ChatViewModel {

    struct UploadResponse: Decodable {
        let uploadUrl: String
        let key: String
    }

    func requestUploadURL(
        filename: String,
        contentType: String
    ) async throws -> UploadResponse {

        let url = URL(string: "https://signalingserver-f98f.onrender.com/upload-url")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body = [
            "filename": filename,
            "contentType": contentType
        ]

        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(UploadResponse.self, from: data)
    }

    func uploadToS3(
        uploadUrl: String,
        data: Data,
        contentType: String
    ) async throws {

        var req = URLRequest(url: URL(string: uploadUrl)!)
        req.httpMethod = "PUT"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data

        let (_, response) = try await URLSession.shared.data(for: req)

        guard
            let http = response as? HTTPURLResponse,
            http.statusCode == 200
        else {
            throw NSError(domain: "S3UploadFailed", code: 1)
        }
    }
}
