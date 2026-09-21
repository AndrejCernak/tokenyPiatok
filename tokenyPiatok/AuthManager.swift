import Foundation
import Combine

// MARK: - Auth User Model

struct AuthUser: Codable, Equatable {
    let email: String
    let role: String      // "advisor" | "client"
    let fullName: String

    var isAdvisor: Bool { role == "advisor" }
}

// MARK: - AuthManager

@MainActor
final class AuthManager: ObservableObject {
    static let shared = AuthManager()

    @Published private(set) var currentUser: AuthUser?

    private(set) var token: String?

    private let apiBase = AppConfig.apiBase

    private let keychainTokenKey = "bcs_jwt_token"
    private let userDefaultsUserKey = "bcs_auth_user"

    var isLoggedIn: Bool { currentUser != nil && token != nil }

    private init() {
        restoreFromStorage()
    }

    // MARK: - Restore persisted session ("stay logged in forever")

    private func restoreFromStorage() {
        guard let savedToken = Keychain.read(key: keychainTokenKey),
              let data = UserDefaults.standard.data(forKey: userDefaultsUserKey),
              let user = try? JSONDecoder().decode(AuthUser.self, from: data)
        else {
            return
        }
        self.token = savedToken
        self.currentUser = user
    }

    // MARK: - Login

    enum AuthError: LocalizedError {
        case invalidURL
        case badResponse
        case server(String)

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "Neplatná adresa servera."
            case .badResponse: return "Neočakávaná odpoveď servera."
            case .server(let msg): return msg
            }
        }
    }

    func login(email: String, password: String) async throws {
        guard let url = URL(string: "\(apiBase).auth.login") else {
            throw AuthError.invalidURL
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "email": email,
            "password": password
        ])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            // Heslo sa do denníka nikdy nezapisuje, len e-mail a dôvod.
            AppLog.error("AUTH-LOGIN-FAIL", ["email": email, "dovod": "sieť",
                                             "chyba": error.localizedDescription])
            throw error
        }

        guard let http = response as? HTTPURLResponse else {
            AppLog.error("AUTH-LOGIN-FAIL", ["email": email, "dovod": "neplatná odpoveď servera"])
            throw AuthError.badResponse
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            AppLog.error("AUTH-LOGIN-FAIL", ["email": email, "status": http.statusCode,
                                             "dovod": "odpoveď sa nedá prečítať"])
            throw AuthError.badResponse
        }

        // Frappe vracia chyby ako { "exc_type": ..., "_server_messages": ... } alebo "message"
        guard http.statusCode == 200, let message = json["message"] as? [String: Any] else {
            let serverMsg = (json["message"] as? String)
                ?? Self.extractFrappeError(json)
                ?? "Nesprávny email alebo heslo"
            AppLog.error("AUTH-LOGIN-FAIL", ["email": email, "status": http.statusCode,
                                             "dovod": serverMsg])
            throw AuthError.server(serverMsg)
        }

        guard let success = message["success"] as? Bool, success,
              let token = message["token"] as? String,
              let resolvedEmail = message["email"] as? String,
              let role = message["role"] as? String
        else {
            AppLog.error("AUTH-LOGIN-FAIL", ["email": email, "status": http.statusCode,
                                             "dovod": "odpoveď bez tokenu alebo roly"])
            throw AuthError.server("Prihlásenie zlyhalo")
        }

        let fullName = (message["full_name"] as? String) ?? resolvedEmail
        let user = AuthUser(email: resolvedEmail, role: role, fullName: fullName)

        AppLog.ok("AUTH-LOGIN", ["email": resolvedEmail, "rola": role])
        persist(token: token, user: user)
    }

    // MARK: - Sign out

    func signOut() {
        AppLog.info("AUTH-LOGOUT", ["email": currentUser?.email])
        Keychain.delete(key: keychainTokenKey)
        UserDefaults.standard.removeObject(forKey: userDefaultsUserKey)
        token = nil
        currentUser = nil
    }

    // MARK: - Authorized request helper

    /// Vytvorí URLRequest s pripojenou auth hlavičkou. Vráti nil ak nie je token.
    /// POZOR: token sa posiela v "X-Clerk-Authorization", nie v štandardnom "Authorization".
    /// Frappe totiž zachytí "Authorization: Bearer ..." ako svoju vlastnú OAuth autentifikáciu
    /// a vráti 401 ešte pred spustením nášho endpointu. Backend číta X-Clerk-Authorization ako prvý.
    func authorizedRequest(url: URL, method: String = "GET") -> URLRequest? {
        guard let token = token else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "X-Clerk-Authorization")
        return req
    }

    // MARK: - Private

    private func persist(token: String, user: AuthUser) {
        self.token = token
        self.currentUser = user
        Keychain.save(key: keychainTokenKey, value: token)
        if let data = try? JSONEncoder().encode(user) {
            UserDefaults.standard.set(data, forKey: userDefaultsUserKey)
        }
    }

    private static func extractFrappeError(_ json: [String: Any]) -> String? {
        if let messages = json["_server_messages"] as? String,
           let arrData = messages.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: arrData) as? [String],
           let first = arr.first,
           let firstData = first.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: firstData) as? [String: Any],
           let msg = dict["message"] as? String {
            return msg
        }
        if let exc = json["exception"] as? String {
            return exc
        }
        return nil
    }
}

// MARK: - Keychain Helper

enum Keychain {
    static func save(key: String, value: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess {
            AppLog.error("KEYCHAIN-FAIL", ["kluc": key, "status": status])
        }
    }

    static func read(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}
