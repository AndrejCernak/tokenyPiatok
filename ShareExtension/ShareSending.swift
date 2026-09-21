import Foundation

// MARK: - Spoločné dáta s appkou (App Group)

/// Kontakty a adresy, ktoré appka odloží pre rozšírenie. Rozšírenie nemá
/// prihlásenie ani prístup k backendu, takže si všetko berie odtiaľto.
struct ShareConfig: Codable {
    struct Person: Codable, Identifiable, Equatable {
        let id: String      // e-mail
        let name: String
        let isAdvisor: Bool
    }
    struct Group: Codable, Identifiable, Equatable {
        let id: String
        let name: String
        let members: [String]
    }

    let myEmail: String
    let myName: String
    let uploadBase: String   // odkiaľ sa berie adresa na nahratie súboru
    let sendBase: String     // kam sa posiela hotová správa
    let people: [Person]
    let groups: [Group]
}

/// Správa odoslaná rozšírením. Appka si ju pri najbližšom otvorení doplní
/// do histórie chatu — rozšírenie do jej úložiska nesiaha.
struct OutgoingShare: Codable {
    let messageId: String
    let to: String
    let content: String      // kľúč súboru v úložisku
    let filename: String
    let groupId: String?
    let timestamp: Date
}

enum SharedStore {
    static let appGroup = "group.sk.bcs.client.dev"

    static var directory: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("SharedInbox", isDirectory: true)
    }

    static func loadConfig() -> ShareConfig? {
        guard let url = directory?.appendingPathComponent("share-config.json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ShareConfig.self, from: data)
    }

    /// Pripíše odoslanú správu do zoznamu, ktorý si appka neskôr prevezme.
    static func recordOutgoing(_ item: OutgoingShare) {
        guard let dir = directory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("outgoing.json")

        var all: [OutgoingShare] = []
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONDecoder().decode([OutgoingShare].self, from: data) {
            all = existing
        }
        all.append(item)
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Odosielanie

enum ShareSender {

    enum Failure: LocalizedError {
        case upload
        case send

        var errorDescription: String? {
            switch self {
            case .upload: return "Súbor sa nepodarilo nahrať."
            case .send: return "Správu sa nepodarilo odoslať."
            }
        }
    }

    /// Nahrá súbor a pošle ho ako správu do chatu. Rovnaký postup ako v appke:
    /// najprv adresa na nahratie, potom samotný súbor, nakoniec správa.
    static func send(fileURL: URL,
                     displayName: String,
                     to recipient: String,
                     group: ShareConfig.Group?,
                     config: ShareConfig) async throws {

        let data = try Data(contentsOf: fileURL)
        let contentType = mimeType(for: displayName)

        // 1) adresa na nahratie
        let upload = try await requestUploadURL(filename: displayName,
                                                contentType: contentType,
                                                base: config.uploadBase)
        // 2) samotný súbor
        try await put(data: data, to: upload.uploadUrl, contentType: contentType)

        // 3) správa — cez HTTP, nie cez WebSocket. Socket by odpojil appku,
        //    server drží jedno spojenie na používateľa.
        let messageId = UUID().uuidString
        var body: [String: Any] = [
            "from": config.myEmail,
            "fromName": config.myName,
            "content": upload.key,
            "kind": "file",
            "filename": displayName,
            "messageId": messageId
        ]
        if let group {
            // Skupina: server rozpošle všetkým členom okrem odosielateľa.
            body["members"] = group.members
            body["groupId"] = group.id
            body["groupName"] = group.name
        } else {
            body["to"] = recipient
        }
        try await postMessage(base: config.sendBase, body: body)

        SharedStore.recordOutgoing(
            OutgoingShare(messageId: messageId,
                          to: group?.id ?? recipient,
                          content: upload.key,
                          filename: displayName,
                          groupId: group?.id,
                          timestamp: Date())
        )
    }

    // MARK: Kroky

    private struct UploadResponse: Decodable {
        let uploadUrl: String
        let key: String
    }

    private static func requestUploadURL(filename: String,
                                         contentType: String,
                                         base: String) async throws -> UploadResponse {
        guard let url = URL(string: base + "/upload-url") else { throw Failure.upload }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(
            withJSONObject: ["filename": filename, "contentType": contentType]
        )
        req.timeoutInterval = 60

        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(UploadResponse.self, from: data)
        else { throw Failure.upload }
        return decoded
    }

    private static func put(data: Data, to uploadUrl: String, contentType: String) async throws {
        guard let url = URL(string: uploadUrl) else { throw Failure.upload }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120

        let (_, response) = try await URLSession.shared.upload(for: req, from: data)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.upload }
    }

    private static func postMessage(base: String, body: [String: Any]) async throws {
        guard let url = URL(string: base + "/send-chat") else { throw Failure.send }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 30

        let (_, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.send }
    }

    private static func mimeType(for filename: String) -> String {
        switch (filename as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "heic": return "image/heic"
        case "gif": return "image/gif"
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }
}
