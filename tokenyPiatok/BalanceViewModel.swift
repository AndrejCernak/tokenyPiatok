import Foundation

// MARK: - Token Model (opravený)
struct Token: Identifiable, Decodable {
    let id: String
    let issuedYear: Int?
    let minutesRemaining: Int
    let status: String
}

// MARK: - Root Response
struct RootBalanceResponse: Decodable {
    let message: BalanceResponse
}

// MARK: - Balance Data
struct BalanceResponse: Decodable {
    let userId: String
    let totalMinutes: Int
    let tokens: [Token]
}

// MARK: - ViewModel
@MainActor
final class BalanceViewModel: ObservableObject {
    @Published var totalMinutes: Int = 0
    @Published var tokens: [Token] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    var tokenCount: Int {
        tokens.count
    }

    func fetchBalance(userId: String) async {
        isLoading = true
        defer { isLoading = false }

        do {
            let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? userId
            guard let url = URL(string: "\(AppConfig.apiBase).user.balance?userId=\(encodedUserId)") else {
                errorMessage = "❌ Invalid URL"
                return
            }

            guard let req = AuthManager.shared.authorizedRequest(url: url) else {
                errorMessage = "❌ No session"
                return
            }

            let (data, _) = try await URLSession.shared.data(for: req)

            let decoded = try JSONDecoder().decode(RootBalanceResponse.self, from: data)

            self.totalMinutes = decoded.message.totalMinutes
            self.tokens = decoded.message.tokens
            UserDefaults.standard.set(decoded.message.totalMinutes, forKey: "totalMinutes") // ✅


        } catch {
            AppLog.error("NET-ZOSTATOK", ["chyba": error.localizedDescription])
            errorMessage = "Zostatok sa nepodarilo načítať."
        }
    }
}
