import Foundation

/// Centrálna konfigurácia backendu.
/// Dev target (bundle sk.bcs.client.dev) hovorí s dev serverom,
/// produkčný target (sk.bcs.client) s produkčným Frappe Cloud.
enum AppConfig {
    static let isDevBuild = (Bundle.main.bundleIdentifier ?? "").hasSuffix(".dev")

    static let apiBase: String = isDevBuild
        ? "https://dev1.babylogroup.com/api/method/bcservices.api"
        : "https://bcservices.f.frappe.cloud/api/method/bcservices.api"

    /// Signaling server (hovory + chat). Dev inštancia beží z vetvy conference-calls;
    /// produkčná sa na ňu prepne až po zlúčení vetvy do main.
    static let signalingURL: URL = isDevBuild
        ? URL(string: "wss://bcs-signaling-server.onrender.com/ws")!
        : URL(string: "wss://signalingserver-f98f.onrender.com/ws")!

    /// HTTP adresa toho istého signalizačného servera (posielanie správ zo
    /// Share rozšírenia, ktoré nemôže mať vlastný WebSocket).
    static var signalingHTTPBase: String {
        var url = signalingURL.absoluteString
        if url.hasSuffix("/ws") { url.removeLast(3) }
        return url.replacingOccurrences(of: "wss://", with: "https://")
    }

    /// Súbory chatu idú vždy cez produkčný server — tam sú nastavené prístupy
    /// k úložisku a odtiaľ sa aj sťahujú.
    static let fileStorageBase = "https://signalingserver-f98f.onrender.com"
}
