import Foundation

/// Súbor, ktorý používateľ nazdieľal z inej aplikácie a čaká na odoslanie.
struct ShareInboxItem: Codable, Identifiable, Equatable {
    let file: String   // názov v spoločnom úložisku
    let name: String   // pôvodný názov pre zobrazenie
    var id: String { file }
}

/// Kontakty a adresy, ktoré appka odkladá pre Share rozšírenie. To nemá
/// prihlásenie ani prístup k backendu, takže si všetko berie odtiaľto.
/// Tvar musí sedieť s `ShareConfig` v rozšírení.
struct SharedShareConfig: Codable {
    struct Person: Codable { let id: String; let name: String; let isAdvisor: Bool }
    struct Group: Codable { let id: String; let name: String; let members: [String] }

    let myEmail: String
    let myName: String
    let uploadBase: String
    let sendBase: String
    let people: [Person]
    let groups: [Group]
}

/// Správa, ktorú odoslalo rozšírenie. Appka si ju doplní do histórie chatu.
struct OutgoingShare: Codable {
    let messageId: String
    let to: String
    let content: String
    let filename: String
    let groupId: String?
    let timestamp: Date
}

/// Spoločné úložisko medzi appkou a Share rozšírením (App Group).
/// Rozšírenie sem súbory ukladá, appka ich odtiaľto odosiela.
enum ShareInbox {

    /// Dev a produkcia majú vlastnú skupinu, nech si dáta nemiešajú.
    static var appGroup: String {
        AppConfig.isDevBuild ? "group.sk.bcs.client.dev" : "group.sk.bcs.client"
    }

    private static var directory: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("SharedInbox", isDirectory: true)
    }

    private static var manifest: URL? {
        directory?.appendingPathComponent("inbox.json")
    }

    /// Čo práve čaká na odoslanie. Položky bez súboru na disku sa preskočia —
    /// úložisko mohol vyčistiť systém.
    static func pending() -> [ShareInboxItem] {
        guard let manifest, let dir = directory,
              let data = try? Data(contentsOf: manifest),
              let items = try? JSONDecoder().decode([ShareInboxItem].self, from: data)
        else { return [] }

        return items.filter {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.file).path)
        }
    }

    static func url(for item: ShareInboxItem) -> URL? {
        directory?.appendingPathComponent(item.file)
    }

    /// Prekopíruje súbor do dočasného priečinka appky. Odosielanie beží na
    /// pozadí, takže nemôže čítať zo zdieľaného úložiska, ktoré medzitým
    /// vyprázdnime.
    static func makeLocalCopy(of item: ShareInboxItem) -> URL? {
        guard let source = url(for: item) else { return nil }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "-" + item.name)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            return destination
        } catch {
            AppLog.error("ZDIELANIE-CHYBA", ["chyba": error.localizedDescription])
            return nil
        }
    }

    /// Zmaže čakajúce súbory (po odoslaní alebo po zrušení). Konfiguráciu pre
    /// rozšírenie necháva — bez nej by po prvom zdieľaní stratilo kontakty.
    static func clear() {
        guard let dir = directory, let manifest else { return }
        let keep: Set<String> = ["share-config.json", "outgoing.json"]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where !keep.contains(f.lastPathComponent) {
            try? FileManager.default.removeItem(at: f)
        }
        try? FileManager.default.removeItem(at: manifest)
    }

    // MARK: - Podklady pre rozšírenie

    private static var configURL: URL? { directory?.appendingPathComponent("share-config.json") }
    private static var outgoingURL: URL? { directory?.appendingPathComponent("outgoing.json") }

    /// Stiahne kontakty a skupiny a odloží ich pre rozšírenie. Volá sa pri
    /// štarte a pri návrate do appky — rozšírenie inak nemá odkiaľ vziať,
    /// komu sa dá písať.
    @MainActor
    static func refreshSharedConfig(user: AuthUser) async {
        guard let dir = directory else { return }   // produkčný build zatiaľ nemá App Group

        var people: [SharedShareConfig.Person] = []
        let path = user.isAdvisor ? "auth.get_my_connected_users" : "auth.get_my_advisors"
        if let url = URL(string: "\(AppConfig.apiBase).\(path)"),
           let request = AuthManager.shared.authorizedRequest(url: url),
           let (data, _) = try? await URLSession.shared.data(for: request) {
            if user.isAdvisor {
                if let root = try? JSONDecoder().decode(ConnectedUsersRootResponse.self, from: data) {
                    people = root.message.users.map {
                        .init(id: $0.email, name: $0.name, isAdvisor: $0.type == "advisor")
                    }
                }
            } else {
                if let root = try? JSONDecoder().decode(FrappeResponse.self, from: data) {
                    people = root.message.advisors.map {
                        .init(id: $0.email, name: $0.name, isAdvisor: true)
                    }
                }
            }
        }

        let groups = GroupStore.shared.groups.map {
            SharedShareConfig.Group(id: $0.id, name: $0.name, members: $0.members.map { $0.email })
        }

        // Bez kontaktov konfiguráciu neprepisuj — sieť mohla zlyhať a rozšírenie
        // by prišlo o zoznam, ktorý predtým fungoval.
        guard !people.isEmpty || !groups.isEmpty else { return }

        let config = SharedShareConfig(
            myEmail: user.email,
            myName: user.fullName,
            uploadBase: AppConfig.fileStorageBase,
            sendBase: AppConfig.signalingHTTPBase,
            people: people,
            groups: groups
        )

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(config), let url = configURL {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Doplní do histórie chatu správy, ktoré odoslalo rozšírenie.
    static func mergeOutgoing(myEmail: String) {
        guard let url = outgoingURL,
              let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([OutgoingShare].self, from: data),
              !items.isEmpty
        else { return }

        for item in items {
            let conversation = item.groupId.map { ConversationId.group($0) }
                ?? ConversationId.direct(myEmail, item.to)
            let message = ChatMessage(
                id: item.messageId,
                from: myEmail,
                to: item.to,
                content: item.content,
                timestamp: item.timestamp,
                isMine: true,
                kind: .file,
                filename: item.filename,
                groupId: item.groupId
            )
            LocalChatStore.shared.append(message, conversationId: conversation)
        }
        try? FileManager.default.removeItem(at: url)
    }
}
