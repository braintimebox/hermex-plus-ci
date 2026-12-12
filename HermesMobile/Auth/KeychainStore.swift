import Foundation
import KeychainAccess

protocol KeychainStoring {
    func save(_ value: String, forKey key: KeychainStore.Key) throws
    func load(_ key: KeychainStore.Key) throws -> String?
    func delete(_ key: KeychainStore.Key) throws

    // Per-server-scoped variants (#16): the same logical key namespaced by a
    // stable server identifier (the normalized server URL), so secrets like the
    // custom request headers are stored separately per configured server and one
    // server's credentials are never read or cleared for another.
    func save(_ value: String, forKey key: KeychainStore.Key, scope: String) throws
    func load(_ key: KeychainStore.Key, scope: String) throws -> String?
    func delete(_ key: KeychainStore.Key, scope: String) throws
}

struct KeychainStore: KeychainStoring {
    enum Key: String {
        case serverURL = "server_url"
        // JSON-encoded [{name, value}] of user-supplied request headers (#255).
        // Values may be secrets, so the list lives in the Keychain, not defaults.
        case customHeaders = "custom_headers"
        // JSON-encoded multi-server registry (server list + active id). The server
        // URL is treated as a credential, so the registry
        // lives in the Keychain, not UserDefaults (#15).
        case servers = "servers"
        case botConnection = "bot_connection"
        // One push pairing per server, written by the dashboard provisioning
        // flow and read by the notification service extension.
        case pushPairing = "push_pairing"
    }

    // HERMEX-FORK 4.5.41: у сборки без entitlement (неподписанный CI-тест-хост,
    // установка без профиля) Keychain отвечает `-34018`, и КАЖДЫЙ вызов висит до
    // системного таймаута (~60 с). В логе шарда 3 это 83 повтора ≈ 50 минут
    // простоя при минуте самих тестов. После первой такой ошибки уходим в память
    // и больше Keychain не трогаем: значения живут до конца процесса, что для
    // теста и для сборки без доступа к связке ключей — единственно верное
    // поведение. На устройстве с валидной подписью флаг не взводится никогда.
    private static let fallbackLock = NSLock()
    private static var keychainUnavailable = false
    private static var memoryStore: [String: String] = [:]

    private let keychain: Keychain

    init(service: String? = nil) {
        let service = service
            ?? Bundle.main.object(forInfoDictionaryKey: "HermesKeychainService") as? String
            ?? Bundle.main.bundleIdentifier
            ?? "com.uzairansar.hermesmobile"
        self.keychain = Keychain(service: service)
            .accessibility(.afterFirstUnlockThisDeviceOnly)
    }

    func save(_ value: String, forKey key: Key) throws {
        try setValue(value, key: key.rawValue)
    }

    func load(_ key: Key) throws -> String? {
        try value(for: key.rawValue)
    }

    func delete(_ key: Key) throws {
        try remove(key.rawValue)
    }

    func save(_ value: String, forKey key: Key, scope: String) throws {
        try setValue(value, key: Self.scopedKey(key, scope: scope))
    }

    func load(_ key: Key, scope: String) throws -> String? {
        try value(for: Self.scopedKey(key, scope: scope))
    }

    func delete(_ key: Key, scope: String) throws {
        try remove(Self.scopedKey(key, scope: scope))
    }

    /// Namespaces a logical key by a server scope. `::` can't appear in a key's
    /// raw value (they're lowercase identifiers), so it's an unambiguous separator
    /// and the legacy unscoped account (`custom_headers`) never collides with a
    /// scoped one (`custom_headers::https://host`).
    static func scopedKey(_ key: Key, scope: String) -> String {
        "\(key.rawValue)::\(scope)"
    }

    // MARK: - Keychain with an entitlement-free fallback

    /// `errSecMissingEntitlement` (-34018): the client has neither
    /// `application-identifier` nor `keychain-access-groups`. Retrying cannot fix
    /// it — the process lacks the entitlement for its whole lifetime.
    private static func isEntitlementError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.code == -34018 { return true }
        // KeychainAccess описывает её как `Status.missingEntitlement`; строковое
        // сравнение не тянет зависимость от конкретной раскладки enum в SDK.
        return "\(error)".contains("missingEntitlement")
    }

    private static func markKeychainUnavailable(_ error: Error) {
        fallbackLock.lock()
        let alreadyMarked = keychainUnavailable
        keychainUnavailable = true
        fallbackLock.unlock()
        if !alreadyMarked {
            NSLog("[HermexKeychain] Keychain недоступен (%@) — перехожу на память до конца процесса", "\(error)")
        }
    }

    private static var isFallbackActive: Bool {
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        return keychainUnavailable
    }

    private static func memoryValue(_ key: String) -> String? {
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        return memoryStore[key]
    }

    private static func storeInMemory(_ value: String, key: String) {
        fallbackLock.lock()
        memoryStore[key] = value
        fallbackLock.unlock()
    }

    private static func removeFromMemory(_ key: String) {
        fallbackLock.lock()
        memoryStore.removeValue(forKey: key)
        fallbackLock.unlock()
    }

    private func setValue(_ value: String, key: String) throws {
        guard !Self.isFallbackActive else {
            Self.storeInMemory(value, key: key)
            return
        }
        do {
            try keychain.set(value, key: key)
        } catch {
            guard Self.isEntitlementError(error) else { throw error }
            Self.markKeychainUnavailable(error)
            Self.storeInMemory(value, key: key)
        }
    }

    private func value(for key: String) throws -> String? {
        guard !Self.isFallbackActive else { return Self.memoryValue(key) }
        do {
            return try keychain.get(key)
        } catch {
            guard Self.isEntitlementError(error) else { throw error }
            Self.markKeychainUnavailable(error)
            return Self.memoryValue(key)
        }
    }

    private func remove(_ key: String) throws {
        guard !Self.isFallbackActive else {
            Self.removeFromMemory(key)
            return
        }
        do {
            try keychain.remove(key)
        } catch {
            guard Self.isEntitlementError(error) else { throw error }
            Self.markKeychainUnavailable(error)
            Self.removeFromMemory(key)
        }
    }
}
