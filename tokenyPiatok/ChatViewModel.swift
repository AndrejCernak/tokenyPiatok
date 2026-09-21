import Foundation
import SwiftUI

final class ChatViewModel: ObservableObject {

    // MARK: - Published
    @Published var messages: [ChatMessage] = []
    @Published var inputText: String = ""
    @Published var editingMessageId: String? = nil // ✅ NEW: Track which message is being edited
    @Published var errorMessage: String? = nil // Zobrazí sa v ChatView ako alert
    /// Názov práve odosielaného súboru (nil = nič sa neodosiela) a jeho postup 0…1.
    /// ChatView podľa toho zobrazuje pás s priebehom nad písacím poľom.
    @Published var uploadingFilename: String? = nil
    @Published var uploadProgress: Double = 0

    // MARK: - Private
    private let signaling = SignalingClient.shared
    private let otherUserId: String
    private let myUserId: String
    private let conversationId: String
    /// Skupina, ak ide o skupinovú konverzáciu (1:1 chat má nil).
    private let group: ChatGroup?
    /// Komu správy posielať — v skupine všetkým členom okrem seba.
    private var recipients: [String] {
        group?.others(excluding: myUserId).map { $0.email } ?? [otherUserId]
    }
    /// Blokové observery sa cez removeObserver(self) NEodhlásia — bez tohto
    /// zostávali visieť pri každom otvorení chatu a appka postupne spomaľovala.
    private var observers: [NSObjectProtocol] = []

    // MARK: - Init
    convenience init(myUserId: String, otherUserId: String) {
        self.init(myUserId: myUserId, otherUserId: otherUserId, group: nil)
    }

    /// Skupinová konverzácia.
    convenience init(myUserId: String, group: ChatGroup) {
        self.init(myUserId: myUserId, otherUserId: group.id, group: group)
    }

    private init(myUserId: String, otherUserId: String, group: ChatGroup?) {
        self.myUserId = myUserId
        self.otherUserId = otherUserId
        self.group = group
        self.conversationId = group.map { ConversationId.group($0.id) }
            ?? ConversationId.direct(myUserId, otherUserId)

        // load local history
        self.messages = LocalChatStore.shared.load(conversationId: conversationId)

        // realtime messages
        observers.append(NotificationCenter.default.addObserver(
            forName: .chatMessageReceived,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let self,
                let msg = notification.object as? ChatMessage
            else { return }

            guard self.belongsHere(from: msg.from, to: msg.to, groupId: msg.groupId) else { return }
            guard !self.messages.contains(where: { $0.id == msg.id }) else { return }
            self.messages.append(msg)
        })
        
        // ✅ NEW: Listen for message edits
        observers.append(NotificationCenter.default.addObserver(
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
            
            guard self.belongsHere(from: from, to: to,
                                   groupId: userInfo["groupId"] as? String) else { return }
            
            guard let index = self.messages.firstIndex(where: { $0.id == messageId }) else { return }
            
            var updatedMsg = self.messages[index]
            updatedMsg.content = content
            updatedMsg.isEdited = true
            self.messages[index] = updatedMsg
            
            LocalChatStore.shared.update(updatedMsg, conversationId: self.conversationId)
        })
        
        // ✅ NEW: Listen for message deletes
        observers.append(NotificationCenter.default.addObserver(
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
            
            guard self.belongsHere(from: from, to: to,
                                   groupId: userInfo["groupId"] as? String) else { return }
            
            guard let index = self.messages.firstIndex(where: { $0.id == messageId }) else { return }
            
            var deletedMsg = self.messages[index]
            deletedMsg.isDeleted = true
            deletedMsg.content = "Správa bola vymazaná"
            self.messages[index] = deletedMsg
            
            LocalChatStore.shared.update(deletedMsg, conversationId: self.conversationId)
        })
        
        // ✅ NEW: Listen for reactions
        observers.append(NotificationCenter.default.addObserver(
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
            
            guard self.belongsHere(from: from, to: to,
                                   groupId: userInfo["groupId"] as? String) else { return }
            
            guard let index = self.messages.firstIndex(where: { $0.id == messageId }) else { return }
            
            var updatedMsg = self.messages[index]
            
            if let emoji = userInfo["emoji"] as? String, !emoji.isEmpty {
                updatedMsg.reactions[from] = emoji
            } else {
                updatedMsg.reactions.removeValue(forKey: from)
            }
            
            self.messages[index] = updatedMsg
            LocalChatStore.shared.update(updatedMsg, conversationId: self.conversationId)
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        NotificationCenter.default.removeObserver(self)
    }

    /// Patrí správa do tejto konverzácie? Skupina sa rozlišuje podľa `groupId`,
    /// 1:1 podľa dvojice odosielateľ/príjemca.
    private func belongsHere(from: String, to: String, groupId: String?) -> Bool {
        if let group {
            return groupId == group.id
        }
        guard groupId == nil else { return false }
        return ConversationId.direct(from, to) == conversationId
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

            guard signaling.isConnected else {
                errorMessage = "Nie si pripojený. Úprava sa neodoslala."
                return
            }

            var updatedMsg = messages[index]
            updatedMsg.content = text
            updatedMsg.isEdited = true
            
            messages[index] = updatedMsg
            LocalChatStore.shared.update(updatedMsg, conversationId: conversationId)
            
            if let group {
                signaling.sendGroupChatEdit(groupId: group.id, members: recipients,
                                            messageId: editId, newContent: text)
            } else {
                signaling.sendChatEdit(to: otherUserId, messageId: editId, newContent: text)
            }
            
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
            filename: nil,
            groupId: group?.id
        )

        messages.append(local)
        LocalChatStore.shared.append(local, conversationId: conversationId)

        if let group {
            signaling.sendGroupChatMessage(
                groupId: group.id, groupName: group.name, members: recipients,
                content: text, messageId: messageId, kind: "text", filename: nil
            )
        } else {
            signaling.sendChatMessage(
                to: otherUserId, content: text, messageId: messageId,
                kind: "text", filename: nil
            )
        }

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

        guard signaling.isConnected else {
            errorMessage = "Nie si pripojený. Správu sa nepodarilo vymazať."
            return
        }

        guard let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        
        var deletedMsg = messages[index]
        deletedMsg.isDeleted = true
        deletedMsg.content = "Správa bola vymazaná"
        
        messages[index] = deletedMsg
        LocalChatStore.shared.update(deletedMsg, conversationId: conversationId)
        
        if let group {
            signaling.sendGroupChatDelete(groupId: group.id, members: recipients,
                                          messageId: message.id)
        } else {
            signaling.sendChatDelete(to: otherUserId, messageId: message.id)
        }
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
        
        let emojiToSend = updatedMsg.reactions[myUserId] // nil if removed
        if let group {
            signaling.sendGroupChatReaction(groupId: group.id, members: recipients,
                                            messageId: message.id, emoji: emojiToSend)
        } else {
            signaling.sendChatReaction(to: otherUserId, messageId: message.id, emoji: emojiToSend)
        }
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

            // Meno súboru sa číta pred `do`, aby bolo dostupné aj v `catch`
            // pri zápise chyby do denníka.
            let filename = fileURL.lastPathComponent

            do {
                let data = try Data(contentsOf: fileURL)
                let contentType = fileURL.mimeType

                await MainActor.run {
                    self.uploadingFilename = filename
                    self.uploadProgress = 0
                }
                defer {
                    Task { @MainActor in
                        self.uploadingFilename = nil
                        self.uploadProgress = 0
                    }
                }

                // 1️⃣ request presigned upload URL
                let upload = try await requestUploadURL(
                    filename: filename,
                    contentType: contentType
                )

                try await uploadToS3(
                    uploadUrl: upload.uploadUrl,
                    data: data,
                    contentType: contentType,
                    onProgress: { [weak self] fraction in
                        Task { @MainActor in self?.uploadProgress = fraction }
                    }
                )

                let msg = ChatMessage(
                    id: UUID().uuidString,
                    from: myUserId,
                    to: otherUserId,
                    content: upload.key,          // ✅ TU
                    timestamp: Date(),
                    isMine: true,
                    kind: .file,
                    filename: filename,
                    groupId: group?.id
                )

                DispatchQueue.main.async {
                    self.messages.append(msg)
                    LocalChatStore.shared.append(msg, conversationId: self.conversationId)
                }

                if let group {
                    signaling.sendGroupChatMessage(
                        groupId: group.id, groupName: group.name, members: recipients,
                        content: upload.key, messageId: msg.id, kind: "file", filename: filename
                    )
                } else {
                    signaling.sendChatMessage(
                        to: otherUserId, content: upload.key, messageId: msg.id,
                        kind: "file", filename: filename
                    )
                }

            } catch {
                AppLog.error("CHAT-SUBOR", ["komu": otherUserId, "subor": filename,
                                            "chyba": error.localizedDescription])
                await MainActor.run {
                    self.errorMessage = "Súbor sa nepodarilo odoslať. Skontroluj pripojenie a skús znova."
                }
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
        contentType: String,
        onProgress: @escaping (Double) -> Void = { _ in }
    ) async throws {

        var req = URLRequest(url: URL(string: uploadUrl)!)
        req.httpMethod = "PUT"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")

        // Telo ide cez `upload(from:)`, nie cez httpBody — inak systém neohlasuje
        // priebeh a používateľ by pri veľkom súbore len čakal bez odozvy.
        let progress = UploadProgressReporter(onProgress: onProgress)
        let (_, response) = try await URLSession.shared.upload(
            for: req, from: data, delegate: progress
        )

        guard
            let http = response as? HTTPURLResponse,
            http.statusCode == 200
        else {
            throw NSError(domain: "S3UploadFailed", code: 1)
        }
    }
}


/// Hlási, koľko bajtov už odišlo — podklad pre ukazovateľ priebehu v chate.
private final class UploadProgressReporter: NSObject, URLSessionTaskDelegate {
    private let onProgress: (Double) -> Void

    init(onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}
