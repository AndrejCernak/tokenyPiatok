import Foundation
import Combine

/// Po akom čase mimo appky si znova pýtať PIN.
/// „Vždy" je pôvodné správanie — zamkne pri každom odchode na pozadie,
/// takže PIN pýtal aj po dvoch sekundách v inej appke.
enum PinLockDelay: Int, CaseIterable, Identifiable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case oneHour = 3600

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .immediately:     return "Vždy"
        case .oneMinute:       return "Po 1 minúte"
        case .fiveMinutes:     return "Po 5 minútach"
        case .fifteenMinutes:  return "Po 15 minútach"
        case .oneHour:         return "Po 1 hodine"
        }
    }
}

/// Správa voliteľného PIN zámku appky.
/// PIN je uložený lokálne v Keychain (per zariadenie). Odchod na pozadie sa
/// len zaznamená; zamyká sa až pri návrate, keď bol používateľ preč dlhšie
/// než zvolený interval.
@MainActor
final class PinManager: ObservableObject {
    static let shared = PinManager()

    private let pinKey = "bcs_app_pin"
    private let delayKey = "bcs_pin_lock_delay"
    /// Kedy naposledy appka odišla na pozadie (v UserDefaults, aby to prežilo
    /// aj ukončenie appky systémom).
    private let leftAtKey = "bcs_pin_left_at"

    @Published var isLocked: Bool = false

    @Published var lockDelay: PinLockDelay {
        didSet {
            guard oldValue != lockDelay else { return }
            UserDefaults.standard.set(lockDelay.rawValue, forKey: delayKey)
            AppLog.info("PIN-INTERVAL", ["nastavene": lockDelay.label])
        }
    }

    /// Dĺžka PIN kódu (pevná, 4 číslice).
    static let pinLength = 4

    var isPinSet: Bool { Keychain.read(key: pinKey) != nil }

    private init() {
        let stored = UserDefaults.standard.object(forKey: delayKey) as? Int
        let delay = stored.flatMap(PinLockDelay.init(rawValue:)) ?? .immediately
        lockDelay = delay

        // Studený štart: rozhodni podľa toho, kedy appka naposledy odišla.
        // Keď to nevieme, radšej zamkni.
        let hasPin = Keychain.read(key: pinKey) != nil
        if !hasPin {
            isLocked = false
        } else if delay == .immediately {
            isLocked = true
        } else if let leftAt = UserDefaults.standard.object(forKey: leftAtKey) as? Double {
            isLocked = Date().timeIntervalSince1970 - leftAt >= Double(delay.rawValue)
        } else {
            isLocked = true
        }
    }

    func setPin(_ pin: String) {
        Keychain.save(key: pinKey, value: pin)
        AppLog.info("PIN-SET", ["interval": lockDelay.label])
    }

    func disablePin() {
        Keychain.delete(key: pinKey)
        UserDefaults.standard.removeObject(forKey: leftAtKey)
        isLocked = false
        AppLog.info("PIN-OFF")
    }

    func verify(_ pin: String) -> Bool {
        Keychain.read(key: pinKey) == pin
    }

    /// Appka ide na pozadie. Pri „Vždy" zamkne hneď, inak si len zapamätá čas
    /// a rozhodne sa až pri návrate.
    func appDidEnterBackground() {
        guard isPinSet else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: leftAtKey)
        if lockDelay == .immediately {
            isLocked = true
        }
    }

    /// Návrat do appky — zamkni, ak bol používateľ preč dlhšie než interval.
    func appDidBecomeActive() {
        guard isPinSet, !isLocked else { return }
        guard lockDelay != .immediately else {
            isLocked = true
            return
        }
        guard let leftAt = UserDefaults.standard.object(forKey: leftAtKey) as? Double else { return }
        let away = Date().timeIntervalSince1970 - leftAt
        guard away >= Double(lockDelay.rawValue) else { return }
        isLocked = true
        AppLog.info("PIN-LOCK", ["prec": "\(Int(away))s", "interval": lockDelay.label])
    }

    func unlock() {
        isLocked = false
        UserDefaults.standard.removeObject(forKey: leftAtKey)
    }

    /// „Zabudol som PIN" → PIN sa zruší a používateľ sa odhlási.
    /// Po novom prihlásení heslom si nastaví PIN znova.
    func forgotPin() {
        AppLog.warn("PIN-FORGOT", ["poznamka": "PIN zrušený, odhlasujem"])
        disablePin()
        AuthManager.shared.signOut()
    }
}
