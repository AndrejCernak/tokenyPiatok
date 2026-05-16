import Foundation
import Clerk

class SettingsManager: ObservableObject {
    static let shared = SettingsManager()
    @Published var adminClerkId: String = ""

    func fetchSettings() async {
        // Tvoja URL adresa na získanie nastavení (ak máš na to endpoint)
        // Alebo použijeme existujúci sync_user, ak ti vracia admin_id
        guard let url = URL(string: "https://bcservices.f.frappe.cloud/api/method/bcservices.api.auth.get_settings_public") else { return }
        
        do {
            let (data, _) = try await URLSession.shared.data(for: URLRequest(url: url))
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let message = json["message"] as? [String: Any] {
                DispatchQueue.main.async {
                    self.adminClerkId = message["admin_clerk_id"] as? String ?? ""
                }
            }
        } catch {
            print("❌ Chyba pri sťahovaní nastavení")
        }
    }
}
