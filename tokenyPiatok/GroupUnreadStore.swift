import Foundation

/// Počítadlo neprečítaných správ pre skupiny (per groupId).
/// Views ho čítajú cez @AppStorage(GroupUnreadStore.storageKey).
enum GroupUnreadStore {
    static let storageKey = "groupUnreadCountsData"

    static func counts() -> [String: Int] {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    static func increment(for groupId: String) {
        guard !groupId.isEmpty else { return }
        var current = counts()
        current[groupId, default: 0] += 1
        save(current)
    }

    static func clear(for groupId: String) {
        guard counts()[groupId] != nil else { return }
        var current = counts()
        current[groupId] = nil
        save(current)
    }

    private static func save(_ dict: [String: Int]) {
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}
