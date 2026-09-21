import Foundation

/// Počítadlo zmeškaných hovorov per používateľ (email), perzistentné v UserDefaults.
/// Views ho čítajú cez @AppStorage("missedCallCountsData"), takže sa UI obnoví samo.
enum MissedCallStore {
    static let storageKey = "missedCallCountsData"

    static func counts() -> [String: Int] {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    static func increment(for userId: String) {
        let key = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        var current = counts()
        current[key, default: 0] += 1
        save(current)
    }

    static func clear(for userId: String) {
        let key = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, counts()[key] != nil else { return }
        var current = counts()
        current[key] = nil
        save(current)
    }

    private static func save(_ dict: [String: Int]) {
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}
