import Foundation
import Security

internal protocol TokenStorage {
    func get(_ name: String) -> String?
    func set(_ name: String, value: String) -> Bool
    func remove(_ name: String) -> Bool
    /// Whether the last operation couldn't read or update its item only because the device is locked.
    var isTemporarilyUnavailable: Bool { get }
}

extension TokenStorage {
    var isTemporarilyUnavailable: Bool { return false }
}

internal protocol KeychainClient {
    func get(_ query: [String: Any]) -> (status: OSStatus, data: Data?, accessibility: String?)
    func set(_ query: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func remove(_ query: [String: Any]) -> OSStatus
}

internal class SystemKeychainClient: KeychainClient {
    func get(_ query: [String: Any]) -> (status: OSStatus, data: Data?, accessibility: String?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let item = result as? [String: Any]
        return (status, item?[kSecValueData as String] as? Data, item?[kSecAttrAccessible as String] as? String)
    }

    func set(_ query: [String: Any]) -> OSStatus {
        return SecItemAdd(query as CFDictionary, nil)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        return SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func remove(_ query: [String: Any]) -> OSStatus {
        return SecItemDelete(query as CFDictionary)
    }
}

internal class KeychainTokenStorage: TokenStorage {
    private static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
    /// Used by v0.5.0 to v0.5.4. Another target sharing the access group may still add items with it.
    private static let previousAccessibility = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String

    private let service: String
    private let accessGroup: String?
    private let keychain: KeychainClient
    private(set) var lastErrorStatus: OSStatus?
    private var failedMigrations: Set<String> = []

    var isTemporarilyUnavailable: Bool { return lastErrorStatus == errSecInteractionNotAllowed }

    init(service: String = "io.supertokens.session", accessGroup: String? = nil, keychain: KeychainClient = SystemKeychainClient()) {
        self.service = service
        self.accessGroup = accessGroup
        self.keychain = keychain
    }

    func get(_ name: String) -> String? {
        var query = baseQuery(name)
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        let result = keychain.get(query)
        guard result.status == errSecSuccess, let data = result.data else {
            recordErrorStatus(result.status)
            return nil
        }

        lastErrorStatus = nil
        if result.accessibility == Self.previousAccessibility {
            migrateAccessibility(name)
        }
        return String(data: data, encoding: .utf8)
    }

    private func migrateAccessibility(_ name: String) {
        guard !failedMigrations.contains(name) else { return }

        // Leaves out the value so that this can't overwrite a token another target saved since the read.
        let status = keychain.update(baseQuery(name), attributes: [kSecAttrAccessible as String: Self.accessibility])
        guard status != errSecSuccess else { return }

        recordErrorStatus(status)
        if status != errSecItemNotFound && status != errSecInteractionNotAllowed {
            failedMigrations.insert(name)
        }
    }

    func set(_ name: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else {
            return false
        }

        let query = baseQuery(name)
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: Self.accessibility]
        let updateStatus = keychain.update(query, attributes: update)

        if updateStatus == errSecSuccess {
            lastErrorStatus = nil
            return true
        }

        if updateStatus != errSecItemNotFound {
            recordErrorStatus(updateStatus)
            return false
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = Self.accessibility

        let addStatus = keychain.set(addQuery)
        if addStatus == errSecSuccess {
            lastErrorStatus = nil
            return true
        }

        if addStatus == errSecDuplicateItem {
            let retryStatus = keychain.update(query, attributes: update)
            if retryStatus == errSecSuccess {
                lastErrorStatus = nil
                return true
            }

            recordErrorStatus(retryStatus)
            return false
        }

        recordErrorStatus(addStatus)
        return false
    }

    func remove(_ name: String) -> Bool {
        let status = keychain.remove(baseQuery(name))
        let didRemove = status == errSecSuccess || status == errSecItemNotFound
        if didRemove {
            lastErrorStatus = nil
        } else {
            recordErrorStatus(status)
        }

        return didRemove
    }

    func canStoreTokens() -> Bool {
        let probeKey = "__supertokens_keychain_probe_\(UUID().uuidString)"
        guard set(probeKey, value: "probe") else {
            return false
        }

        return remove(probeKey)
    }

    private func baseQuery(_ name: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name
        ]

        if let accessGroup = accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        return query
    }

    private func recordErrorStatus(_ status: OSStatus) {
        guard status != errSecItemNotFound else {
            lastErrorStatus = nil
            return
        }

        lastErrorStatus = status
        print("SuperTokens: Keychain operation failed with OSStatus \(status)")
    }
}

internal class SDKStorage {
    internal static let frontTokenKey = "supertokens-ios-fronttoken-key"
    internal static let antiCSRFKey = "supertokens-ios-anticsrf-key"
    private static let defaultKeychainService = "io.supertokens.session"
    private static let storageKeyPrefix = "st-storage-item-"
    private static var tokenStorage: TokenStorage = KeychainTokenStorage()
    internal static var keychainClient: KeychainClient = SystemKeychainClient()
    internal static let unavailableError = SuperTokensError.generalError(message: "Session storage is unavailable until the device is unlocked")
    // Guarded by the session coordinator's lock, like every storage operation.
    private static var wasUnavailable = false

    @discardableResult
    internal static func configure(userDefaultsSuiteName: String?, keychainAccessGroup: String?, apiDomain: String? = nil, apiBasePath: String? = nil) -> Bool {
        // userDefaultsSuiteName is only for legacy UserDefaults migration; active sharing uses keychainAccessGroup.
        let keychainStorage = KeychainTokenStorage(
            service: keychainService(apiDomain: apiDomain, apiBasePath: apiBasePath),
            accessGroup: keychainAccessGroup,
            keychain: keychainClient
        )
        tokenStorage = keychainStorage

        if keychainAccessGroup != nil {
            guard keychainStorage.canStoreTokens() || keychainStorage.isTemporarilyUnavailable else { return false }
        }

        // Migrates items from earlier versions now, while the device is most likely to be unlocked.
        _ = canUpdateSession()
        return true
    }

    /// Runs `body` and reports whether the device being locked stopped any of its storage operations.
    /// Call it with the session coordinator's lock held.
    internal static func trackingAvailability<T>(_ body: () -> T) -> (value: T, isUnavailable: Bool) {
        let wasUnavailableBefore = wasUnavailable
        wasUnavailable = false
        let value = body()
        let isUnavailable = wasUnavailable
        wasUnavailable = wasUnavailableBefore || isUnavailable
        return (value, isUnavailable)
    }

    /// Whether every stored session value can be read and, once migrated, updated even if the device locks.
    internal static func canUpdateSession() -> Bool {
        return !SessionStateCoordinator.snapshot {
            sessionKeysInRemovalOrder().forEach { _ = getUnlocked($0) }
        }.isStorageUnavailable
    }

    private static func recordAvailability() {
        wasUnavailable = wasUnavailable || tokenStorage.isTemporarilyUnavailable
    }

    internal static func setTokenStorageForTests(_ storage: TokenStorage) {
        tokenStorage = storage
    }

    internal static func genericKey(_ name: String) -> String {
        return "\(storageKeyPrefix)\(name)"
    }

    internal static func keychainService(apiDomain: String?, apiBasePath: String?) -> String {
        guard let apiDomain = apiDomain, let apiBasePath = apiBasePath else {
            return defaultKeychainService
        }

        return "\(defaultKeychainService).\(apiDomain)\(apiBasePath)"
    }

    internal static func get(_ key: String) -> String? {
        return SessionStateCoordinator.snapshot { getUnlocked(key) }.value
    }

    private static func getUnlocked(_ key: String) -> String? {
        let value = tokenStorage.get(key)
        recordAvailability()
        if value != nil || tokenStorage.isTemporarilyUnavailable {
            return value
        }

        guard let legacyValue = Utils.getUserDefaults().string(forKey: key) else {
            return nil
        }

        let didMigrate = tokenStorage.set(key, value: legacyValue)
        recordAvailability()
        if didMigrate {
            Utils.getUserDefaults().removeObject(forKey: key)
            Utils.getUserDefaults().synchronize()
            return legacyValue
        }

        return nil
    }

    internal static func set(_ key: String, value: String) -> Bool {
        return SessionStateCoordinator.legacyMutation { setUnlocked(key, value: value) }
    }

    private static func setUnlocked(_ key: String, value: String) -> Bool {
        if value.isEmpty {
            return remove(key)
        }

        let didStore = tokenStorage.set(key, value: value)
        recordAvailability()
        guard didStore else {
            return false
        }

        Utils.getUserDefaults().removeObject(forKey: key)
        Utils.getUserDefaults().synchronize()
        return true
    }

    internal static func remove(_ key: String) -> Bool {
        return SessionStateCoordinator.legacyMutation { removeUnlocked(key) }
    }

    private static func removeUnlocked(_ key: String) -> Bool {
        let keychainRemoved = tokenStorage.remove(key)
        recordAvailability()
        Utils.getUserDefaults().removeObject(forKey: key)
        Utils.getUserDefaults().synchronize()
        return keychainRemoved
    }

    /// Fails closed, unless the write failed only because the device is locked.
    internal static func clearAfterFailedWrite() {
        guard !wasUnavailable else { return }
        clearSessionStorage()
    }

    @discardableResult
    internal static func clearSessionStorage() -> Bool {
        return SessionStateCoordinator.legacyMutation { clearSessionStorageUnlocked() }
    }

    private static func clearSessionStorageUnlocked() -> Bool {
        var didClear = true

        for key in sessionKeysInRemovalOrder() {
            didClear = remove(key) && didClear
        }

        FrontToken.clearInMemoryCache()
        AntiCSRF.clearInMemoryCache()

        return didClear
    }

    private static func sessionKeysInRemovalOrder() -> [String] {
        return [
            frontTokenKey,
            genericKey(SuperTokensConstants.ACCESS_TOKEN_NAME),
            genericKey(SuperTokensConstants.REFRESH_TOKEN_NAME),
            genericKey(SuperTokensConstants.LAST_ACCESS_TOKEN_UPDATE),
            genericKey("sIRTFrontend"),
            antiCSRFKey
        ]
    }
}
