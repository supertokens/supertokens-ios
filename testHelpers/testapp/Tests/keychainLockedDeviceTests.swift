import XCTest
import Security
@testable import SuperTokensIOS

private let whenUnlocked = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
private let afterFirstUnlock = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String

/// Models the documented lock-state rules, which a simulator doesn't enforce: reading, adding and updating need the
/// key of the item's accessibility class, and deleting doesn't.
private final class LockableKeychain: KeychainClient {
    enum DeviceState { case unlocked, locked, notUnlockedSinceRestart }
    enum Operation { case read, add, update, delete }

    struct Item: Equatable {
        var value: String
        var accessibility: String
    }

    var state = DeviceState.unlocked
    /// Runs before each operation, and can lock the device or return a status to fail with.
    var onOperation: ((Operation, _ account: String) -> OSStatus?)?
    private(set) var items: [String: Item] = [:]
    private(set) var writes = 0
    private(set) var updates: [[String: Any]] = []
    private let lock = NSRecursiveLock()

    var accounts: [String: Item] {
        Dictionary(uniqueKeysWithValues: items.map { ($0.key.components(separatedBy: "|").last!, $0.value) })
    }

    func seed(_ values: [String: String], accessibility: String, service: String, group: String? = nil) {
        for (account, value) in values { items[key(service, group, account)] = Item(value: value, accessibility: accessibility) }
    }

    func setAccessibility(_ accessibility: String, of account: String) {
        for key in items.keys where key.hasSuffix("|\(account)") { items[key]!.accessibility = accessibility }
    }

    func resetCounts() {
        writes = 0
        updates = []
    }

    private func key(_ service: String, _ group: String?, _ account: String) -> String { "\(service)|\(group ?? "")|\(account)" }

    private func key(_ query: [String: Any]) -> String {
        key(query[kSecAttrService as String] as! String, query[kSecAttrAccessGroup as String] as? String, query[kSecAttrAccount as String] as! String)
    }

    private func isAvailable(_ accessibility: String) -> Bool {
        switch state {
        case .unlocked: return true
        case .locked: return accessibility == afterFirstUnlock
        case .notUnlockedSinceRestart: return false
        }
    }

    private func perform<T>(_ operation: Operation, _ query: [String: Any], failure: (OSStatus) -> T, _ body: (String) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        if let status = onOperation?(operation, query[kSecAttrAccount as String] as! String) { return failure(status) }
        return body(key(query))
    }

    func get(_ query: [String: Any]) -> (status: OSStatus, data: Data?, accessibility: String?) {
        perform(.read, query, failure: { ($0, nil, nil) }) { key in
            guard let item = items[key] else { return (errSecItemNotFound, nil, nil) }
            guard isAvailable(item.accessibility) else { return (errSecInteractionNotAllowed, nil, nil) }
            return (errSecSuccess, Data(item.value.utf8), item.accessibility)
        }
    }

    func set(_ query: [String: Any]) -> OSStatus {
        perform(.add, query, failure: { $0 }) { key in
            let accessibility = query[kSecAttrAccessible as String] as! String
            guard items[key] == nil else { return errSecDuplicateItem }
            guard isAvailable(accessibility) else { return errSecInteractionNotAllowed }
            writes += 1
            items[key] = Item(value: String(decoding: query[kSecValueData as String] as! Data, as: UTF8.self), accessibility: accessibility)
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        perform(.update, query, failure: { $0 }) { key in
            guard var item = items[key] else { return errSecItemNotFound }
            guard isAvailable(item.accessibility) else { return errSecInteractionNotAllowed }
            if let accessibility = attributes[kSecAttrAccessible as String] as? String { item.accessibility = accessibility }
            if let data = attributes[kSecValueData as String] as? Data { item.value = String(decoding: data, as: UTF8.self) }
            writes += 1
            updates.append(attributes)
            items[key] = item
            return errSecSuccess
        }
    }

    func remove(_ query: [String: Any]) -> OSStatus {
        perform(.delete, query, failure: { $0 }) { key in
            guard items.removeValue(forKey: key) != nil else { return errSecItemNotFound }
            writes += 1
            return errSecSuccess
        }
    }
}

/// The Keychain calls made by v0.5.4, which another target sharing the access group may still use.
private struct ReleasedStorage {
    let keychain: KeychainClient
    let service: String
    var group: String?

    private func query(_ account: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        if let group { query[kSecAttrAccessGroup as String] = group }
        return query
    }

    func get(_ account: String) -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return keychain.get(query).data.map { String(decoding: $0, as: UTF8.self) }
    }

    func set(_ account: String, _ value: String) -> OSStatus {
        let data = Data(value.utf8)
        let status = keychain.update(query(account), attributes: [kSecValueData as String: data])
        guard status == errSecItemNotFound else { return status }
        return keychain.set(query(account).merging([kSecValueData as String: data, kSecAttrAccessible as String: whenUnlocked]) { $1 })
    }

    func remove(_ account: String) -> OSStatus { keychain.remove(query(account)) }
}

private final class RecordingClient: NSObject, URLProtocolClient {
    let finished = XCTestExpectation(description: "request finished")
    private(set) var error: Error?
    private(set) var response: URLResponse?

    func urlProtocol(_ protocol: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) { self.response = response }
    func urlProtocol(_ protocol: URLProtocol, didFailWithError error: Error) { self.error = error }
    func urlProtocolDidFinishLoading(_ protocol: URLProtocol) { finished.fulfill() }
    func urlProtocol(_ protocol: URLProtocol, didLoad data: Data) {}
    func urlProtocol(_ protocol: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) {}
    func urlProtocol(_ protocol: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) {}
    func urlProtocol(_ protocol: URLProtocol, didReceive challenge: URLAuthenticationChallenge) {}
    func urlProtocol(_ protocol: URLProtocol, didCancel challenge: URLAuthenticationChallenge) {}
}

final class KeychainLockedDeviceTests: XCTestCase {
    private let service = "io.supertokens.session.https://api.example.com/auth"
    private let group = "TEAM.shared"
    private let accessKey = SDKStorage.genericKey(SuperTokensConstants.ACCESS_TOKEN_NAME)
    private let refreshKey = SDKStorage.genericKey(SuperTokensConstants.REFRESH_TOKEN_NAME)
    private let lastUpdateKey = SDKStorage.genericKey(SuperTokensConstants.LAST_ACCESS_TOKEN_UPDATE)

    private var keychain: LockableKeychain!
    private let lock = NSLock()
    private var recordedEvents: [EventType] = []
    private var recordedPaths: [String] = []
    private var respond: ((URLRequest) -> (status: Int, headers: [String: String]))!

    private var events: [EventType] { lock.lock(); defer { lock.unlock() }; return recordedEvents }
    private var paths: [String] { lock.lock(); defer { lock.unlock() }; return recordedPaths }

    override func setUp() {
        super.setUp()
        reset()
    }

    override func tearDown() {
        keychain.state = .unlocked
        keychain.onOperation = nil
        SuperTokens.resetForTests()
        clearLegacyValues()
        SDKStorage.keychainClient = SystemKeychainClient()
        SDKStorage.configure(userDefaultsSuiteName: nil, keychainAccessGroup: nil)
        super.tearDown()
    }

    private func reset() {
        keychain = LockableKeychain()
        SDKStorage.keychainClient = keychain
        SDKStorage.configure(userDefaultsSuiteName: nil, keychainAccessGroup: nil)
        SuperTokens.resetForTests()
        clearLegacyValues()
        recordedEvents = []
        recordedPaths = []
        respond = { _ in (200, [:]) }
    }

    private func clearLegacyValues() {
        [accessKey, refreshKey, lastUpdateKey, SDKStorage.frontTokenKey, SDKStorage.antiCSRFKey].forEach(UserDefaults.standard.removeObject)
    }

    private func initialize(group: String? = nil) throws {
        try SuperTokens.initialize(apiDomain: "https://api.example.com", tokenTransferMethod: .header, keychainAccessGroup: group, eventHandler: { event in
            self.lock.lock()
            self.recordedEvents.append(event)
            self.lock.unlock()
        })
        let execute: SuperTokensURLProtocol.NetworkRequestExecutor = { request, completion in
            self.lock.lock()
            self.recordedPaths.append(request.url!.path)
            self.lock.unlock()
            let answer = self.respond(request)
            completion(Data("{\"status\":\"OK\"}".utf8), HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers), nil)
        }
        SuperTokensURLProtocol.networkRequestExecutor = execute
        SuperTokens.signOutRequestExecutor = { request, completion in
            let client = RecordingClient()
            let loader = SuperTokensURLProtocol(request: request, cachedResponse: nil, client: client)
            loader.makeRequest(networkRequestExecutor: execute)
            self.wait(for: [client.finished], timeout: 3)
            completion(Data("{\"status\":\"OK\"}".utf8), client.response, client.error)
        }
    }

    private func front(_ payload: String, user: String = "user", expired: Bool = false) -> String {
        try! JSONSerialization.data(withJSONObject: ["uid": user, "ate": expired ? 1 : 9_999_999_999_999, "up": ["value": payload]], options: .sortedKeys).base64EncodedString()
    }

    private func session(expired: Bool = false) -> [String: String] {
        [accessKey: "access-0", refreshKey: "refresh-0", SDKStorage.frontTokenKey: front("0", expired: expired), SDKStorage.antiCSRFKey: "csrf-0", lastUpdateKey: "1"]
    }

    private func rotation(_ id: String) -> [String: String] {
        ["st-access-token": "access-\(id)", "st-refresh-token": "refresh-\(id)", "front-token": front(id), "anti-csrf": "csrf-\(id)"]
    }

    private func startWithReleasedSession(expired: Bool = false, group: String? = nil, state: LockableKeychain.DeviceState = .unlocked) throws {
        keychain.seed(session(expired: expired), accessibility: whenUnlocked, service: service, group: group)
        keychain.state = state
        try initialize(group: group)
    }

    private func storedValues() -> [String: String] { keychain.accounts.mapValues(\.value) }

    @discardableResult
    private func send(_ path: String = "/protected", bearer: String? = nil) -> RecordingClient {
        let client = RecordingClient()
        var request = URLRequest(url: URL(string: "https://api.example.com\(path)")!)
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        SuperTokensURLProtocol(request: request, cachedResponse: nil, client: client).makeRequest()
        wait(for: [client.finished], timeout: 3)
        return client
    }

    private func signOut() -> Error? {
        let finished = expectation(description: "signed out")
        var result: Error?
        SuperTokens.signOut { result = $0; finished.fulfill() }
        wait(for: [finished], timeout: 3)
        return result
    }

    private func assertUnavailable(_ error: Error?, file: StaticString = #filePath, line: UInt = #line) {
        guard case SuperTokensError.generalError(let message)? = error, message.contains("until the device is unlocked") else {
            return XCTFail("Expected a storage unavailable error, got \(String(describing: error))", file: file, line: line)
        }
    }

    private func assertThrowsUnavailable<T>(_ body: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { assertUnavailable($0, file: file, line: line) }
    }

    // MARK: Migration

    func testInitializeMakesExistingItemsReadableWhileLocked() throws {
        for group in [nil, group] {
            reset()
            try startWithReleasedSession(group: group)

            XCTAssertEqual(keychain.accounts, session().mapValues { .init(value: $0, accessibility: afterFirstUnlock) })
            XCTAssertTrue(keychain.updates.allSatisfy { $0[kSecValueData as String] == nil }, "Migration must not rewrite tokens")

            keychain.state = .locked
            XCTAssertEqual(SuperTokens.getAccessToken(), "access-0")
            XCTAssertNil(send().error)
        }
    }

    func testReadsWriteNothingOnceItemsAreMigrated() throws {
        try startWithReleasedSession()
        keychain.resetCounts()

        for _ in 0..<5 {
            XCTAssertTrue(SuperTokens.doesSessionExist())
            XCTAssertEqual(SuperTokens.getSessionSnapshot().refreshToken, "refresh-0")
            send()
        }
        XCTAssertEqual(keychain.writes, 0)
    }

    func testMigrationIsRetriedAfterUnlock() throws {
        try startWithReleasedSession(state: .locked)
        XCTAssertEqual(keychain.accounts, session().mapValues { .init(value: $0, accessibility: whenUnlocked) })

        keychain.state = .unlocked
        _ = SuperTokens.getSessionSnapshot()
        XCTAssertEqual(keychain.accounts, session().mapValues { .init(value: $0, accessibility: afterFirstUnlock) })
    }

    func testMigrationInterruptedAtAnyItemKeepsEveryToken() throws {
        for migrated in 0..<5 {
            reset()
            var updates = 0
            keychain.onOperation = { operation, _ in
                if operation == .update {
                    if updates == migrated { self.keychain.state = .locked }
                    updates += 1
                }
                return nil
            }
            try startWithReleasedSession()
            XCTAssertEqual(storedValues(), session())
            XCTAssertEqual(keychain.accounts.values.filter { $0.accessibility == afterFirstUnlock }.count, migrated)

            assertUnavailable(send().error)
            assertThrowsUnavailable(try SuperTokens.attemptRefreshingSession())
            assertUnavailable(signOut())
            XCTAssertEqual(paths, [])
            XCTAssertEqual(events, [])

            keychain.onOperation = nil
            keychain.state = .unlocked
            XCTAssertNil(send().error)
            _ = SuperTokens.getSessionSnapshot()
            XCTAssertEqual(keychain.accounts, session().mapValues { .init(value: $0, accessibility: afterFirstUnlock) })
        }
    }

    func testMigrationFailureKeepsTokenAndIsNotRepeatedOnEveryRead() throws {
        var attempts = 0
        keychain.onOperation = { operation, _ in
            guard operation == .update else { return nil }
            attempts += 1
            return errSecParam
        }
        try startWithReleasedSession()
        for _ in 0..<5 { XCTAssertEqual(SuperTokens.getSessionSnapshot().accessToken, "access-0") }

        XCTAssertEqual(attempts, 5, "One attempt per item")
        XCTAssertEqual(storedValues(), session())
    }

    func testTargetsWithOlderSDKCanShareMigratedItems() throws {
        try startWithReleasedSession(group: group)
        let released = ReleasedStorage(keychain: keychain, service: service, group: group)

        XCTAssertEqual(released.get(accessKey), "access-0")
        XCTAssertEqual(released.set(accessKey, "access-released"), errSecSuccess)
        XCTAssertEqual(keychain.accounts[accessKey], .init(value: "access-released", accessibility: afterFirstUnlock))

        // Signing out and in again recreates the item with the old accessibility.
        XCTAssertEqual(released.remove(accessKey), errSecSuccess)
        XCTAssertEqual(released.set(accessKey, "access-recreated"), errSecSuccess)
        XCTAssertEqual(keychain.accounts[accessKey]?.accessibility, whenUnlocked)
        XCTAssertEqual(SuperTokens.getAccessToken(), "access-recreated")
        XCTAssertEqual(keychain.accounts[accessKey]?.accessibility, afterFirstUnlock)
    }

    func testMigrationDoesNotOverwriteTokenSavedByAnotherTarget() throws {
        let released = ReleasedStorage(keychain: keychain, service: service, group: group)
        keychain.onOperation = { operation, account in
            guard operation == .update, account == self.accessKey else { return nil }
            self.keychain.onOperation = nil
            XCTAssertEqual(released.set(self.accessKey, "access-newer"), errSecSuccess)
            return nil
        }
        try startWithReleasedSession(group: group)

        XCTAssertEqual(keychain.accounts[accessKey], .init(value: "access-newer", accessibility: afterFirstUnlock))
    }

    // The simulator doesn't enforce lock state, but it does run the real Keychain's attribute handling.
    func testSystemKeychainMigratesAndStaysReadableByReleasedVersion() {
        let service = "io.supertokens.test.migration.\(UUID().uuidString)"
        let system = SystemKeychainClient()
        let released = ReleasedStorage(keychain: RawKeychain(), service: service)
        defer { _ = released.remove("token") }
        func accessibility() -> String? { RawKeychain.accessibility(service: service, account: "token") }

        XCTAssertEqual(released.set("token", "value"), errSecSuccess)
        XCTAssertEqual(accessibility(), whenUnlocked)

        let storage = KeychainTokenStorage(service: service, keychain: system)
        XCTAssertEqual(storage.get("token"), "value")
        XCTAssertEqual(accessibility(), afterFirstUnlock)
        XCTAssertEqual(storage.get("token"), "value")

        XCTAssertEqual(released.get("token"), "value")
        XCTAssertEqual(released.set("token", "downgraded"), errSecSuccess)
        XCTAssertEqual(accessibility(), afterFirstUnlock)
        XCTAssertEqual(storage.get("token"), "downgraded")

        XCTAssertEqual(released.remove("token"), errSecSuccess)
        XCTAssertEqual(released.set("token", "old"), errSecSuccess)
        XCTAssertTrue(storage.set("token", value: "new"))
        XCTAssertEqual(accessibility(), afterFirstUnlock)
        XCTAssertEqual(storage.get("token"), "new")
    }

    func testLegacyUserDefaultsValuesWaitForStorageToBecomeAvailable() throws {
        session().forEach { UserDefaults.standard.set($1, forKey: $0) }
        keychain.state = .notUnlockedSinceRestart
        try initialize()

        XCTAssertTrue(SuperTokens.doesSessionExist())
        assertUnavailable(send().error)
        XCTAssertEqual(UserDefaults.standard.string(forKey: refreshKey), "refresh-0")

        keychain.state = .unlocked
        XCTAssertNil(send().error)
        _ = SuperTokens.getSessionSnapshot()
        XCTAssertEqual(keychain.accounts, session().mapValues { .init(value: $0, accessibility: afterFirstUnlock) })
        XCTAssertNil(UserDefaults.standard.string(forKey: refreshKey))
        XCTAssertEqual(events, [])
    }

    // MARK: Unavailable storage

    func testUnavailableStorageIsNotReportedAsNoSession() throws {
        for expired in [false, true] {
            for state in [LockableKeychain.DeviceState.locked, .notUnlockedSinceRestart] {
                reset()
                try startWithReleasedSession(expired: expired, state: state)
                var snapshots = 0
                SuperTokens.addSessionListener { _ in snapshots += 1 }

                XCTAssertTrue(SuperTokens.doesSessionExist())
                XCTAssertNil(SuperTokens.getAccessToken())
                assertThrowsUnavailable(try SuperTokens.getUserId())
                assertThrowsUnavailable(try SuperTokens.getAccessTokenPayloadSecurely())
                assertThrowsUnavailable(try SuperTokens.attemptRefreshingSession())
                assertUnavailable(send().error)
                assertUnavailable(signOut())

                XCTAssertEqual(paths, [], "Nothing may be sent without the stored tokens")
                XCTAssertEqual(events, [])
                XCTAssertEqual(snapshots, 0)
                XCTAssertEqual(keychain.writes, 0)
                XCTAssertEqual(storedValues(), session(expired: expired))

                keychain.state = .unlocked
                respond = { _ in (200, self.rotation("1")) }
                XCTAssertTrue(try SuperTokens.attemptRefreshingSession())
                XCTAssertEqual(SuperTokens.getAccessToken(), "access-1")
            }
        }
    }

    func testRequestsAreStillSentWithoutASessionBeforeFirstUnlock() throws {
        keychain.state = .notUnlockedSinceRestart
        try initialize()

        XCTAssertFalse(SuperTokens.doesSessionExist())
        XCTAssertNil(send().error)
        XCTAssertEqual(paths, ["/protected"])
        XCTAssertNil(signOut())
        XCTAssertEqual(events, [.SIGN_OUT])
    }

    func testStorageBecomingUnavailableBeforeA401DoesNotEndSession() throws {
        try startWithReleasedSession()
        respond = { _ in
            self.keychain.state = .notUnlockedSinceRestart
            return (401, [:])
        }
        assertUnavailable(send().error)

        XCTAssertEqual(paths, ["/protected"])
        XCTAssertEqual(events, [])
        XCTAssertEqual(storedValues(), session())
    }

    func testAccessGroupInitializationOnlyFailsPermanentlyForPermanentErrors() throws {
        try startWithReleasedSession(group: group, state: .notUnlockedSinceRestart)
        XCTAssertTrue(SuperTokens.isInitCalled)
        keychain.state = .unlocked
        XCTAssertEqual(SuperTokens.getAccessToken(), "access-0")

        reset()
        keychain.onOperation = { _, _ in errSecMissingEntitlement }
        XCTAssertThrowsError(try initialize(group: group))
        XCTAssertFalse(SuperTokens.isInitCalled)
    }

    // MARK: Refresh

    func testDeviceLockingBeforeAnyWriteOfARefreshStillSavesIt() throws {
        for lockedWrite in 0..<6 {
            reset()
            try startWithReleasedSession()
            respond = { _ in
                var writes = 0
                self.keychain.onOperation = { operation, _ in
                    guard operation != .read else { return nil }
                    if writes == lockedWrite { self.keychain.state = .locked }
                    writes += 1
                    return nil
                }
                return (200, self.rotation("1"))
            }

            XCTAssertTrue(try SuperTokens.attemptRefreshingSession())
            XCTAssertEqual(keychain.state, .locked)
            let stored = SuperTokens.getSessionSnapshot()
            XCTAssertEqual([stored.accessToken, stored.refreshToken, stored.frontToken, stored.antiCSRFToken], ["access-1", "refresh-1", front("1"), "csrf-1"])
            XCTAssertEqual(events, [.ACCESS_TOKEN_PAYLOAD_UPDATED, .REFRESH_SESSION])
        }
    }

    func testRefreshIsNotSentWhenItsTokensCouldNotBeSaved() throws {
        try startWithReleasedSession()
        for key in session().keys {
            keychain.setAccessibility(whenUnlocked, of: key)
            keychain.onOperation = { operation, account in
                if operation == .update, account == key { self.keychain.state = .locked }
                return nil
            }
            assertThrowsUnavailable(try SuperTokens.attemptRefreshingSession())
            keychain.onOperation = nil
            keychain.state = .unlocked
        }
        XCTAssertEqual(paths, [])
        XCTAssertEqual(events, [])
        XCTAssertEqual(storedValues(), session())
    }

    func testUnavailableWriteDuringRefreshKeepsAUsableSession() throws {
        // Refresh, access, last update, front and anti-CSRF tokens. The refresh token is saved first.
        for failedWrite in 0..<5 {
            reset()
            try startWithReleasedSession()
            let generation = SuperTokens.getSessionSnapshot().generation
            respond = { _ in
                var updates = 0
                self.keychain.onOperation = { operation, _ in
                    guard operation == .update else { return nil }
                    updates += 1
                    return updates > failedWrite ? errSecInteractionNotAllowed : nil
                }
                return (200, self.rotation("1"))
            }
            assertThrowsUnavailable(try SuperTokens.attemptRefreshingSession())

            keychain.onOperation = nil
            XCTAssertEqual(events, [])
            XCTAssertEqual(SuperTokens.getSessionSnapshot().generation, generation)
            XCTAssertEqual(Set(storedValues().keys), Set(session().keys))
            let expectedRefresh = failedWrite == 0 ? "refresh-0" : "refresh-1"
            XCTAssertEqual(SuperTokens.getRefreshToken(), expectedRefresh)

            respond = { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedRefresh)")
                return (200, self.rotation("2"))
            }
            XCTAssertTrue(try SuperTokens.attemptRefreshingSession())
            XCTAssertEqual(SuperTokens.getAccessToken(), "access-2")
        }
    }

    /// Runs `check` for each write of each incomplete response, through both `attemptRefreshingSession` and a refresh
    /// request sent by the app. From `failedWrite` on, updates fail with `status`; a nil status locks the device instead.
    private func forEachIncompleteRefresh(failingWith status: OSStatus?, _ check: (_ error: Error?, _ failedWrite: Int, _ headers: [String: String]) throws -> Void) throws {
        let responses: [(headers: [String: String], writes: Int)] = [
            (["st-refresh-token": "refresh-1"], 1),
            (["st-refresh-token": "refresh-1", "front-token": front("1")], 1),
            (["st-refresh-token": "refresh-1", "st-access-token": "access-1"], 2),
            (["st-refresh-token": "refresh-1", "st-access-token": "access-1", "front-token": "malformed"], 2)
        ]
        for sentByApp in [false, true] {
            for (headers, writes) in responses {
                for failedWrite in 0..<writes {
                    reset()
                    try startWithReleasedSession()
                    respond = { _ in
                        var updates = 0
                        self.keychain.onOperation = { operation, _ in
                            guard operation == .update else { return nil }
                            updates += 1
                            guard updates > failedWrite else { return nil }
                            if status == nil { self.keychain.state = .locked }
                            return status
                        }
                        return (200, headers)
                    }
                    var error: Error?
                    if sentByApp {
                        error = send("/auth/session/refresh", bearer: "refresh-0").error
                    } else {
                        XCTAssertThrowsError(try SuperTokens.attemptRefreshingSession()) { error = $0 }
                    }
                    keychain.onOperation = nil
                    try check(error, failedWrite, headers)
                }
            }
        }
    }

    func testDeviceLockingDuringIncompleteRefreshStillSavesItsRefreshToken() throws {
        try forEachIncompleteRefresh(failingWith: nil) { _, _, headers in
            XCTAssertEqual(keychain.state, .locked)
            XCTAssertEqual(SuperTokens.getRefreshToken(), "refresh-1")
            XCTAssertEqual(SuperTokens.getAccessToken(), headers["st-access-token"] ?? "access-0")
            XCTAssertEqual(SuperTokens.getFrontToken(), front("0"))
            XCTAssertEqual(events, [])
        }
    }

    func testUnavailableWriteDuringIncompleteRefreshKeepsAUsableSession() throws {
        try forEachIncompleteRefresh(failingWith: errSecInteractionNotAllowed) { error, failedWrite, _ in
            assertUnavailable(error)
            XCTAssertEqual(events, [])
            let expectedRefresh = failedWrite == 0 ? "refresh-0" : "refresh-1"
            XCTAssertEqual(storedValues(), session().merging([refreshKey: expectedRefresh]) { $1 })

            respond = { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(expectedRefresh)")
                return (200, self.rotation("2"))
            }
            XCTAssertTrue(try SuperTokens.attemptRefreshingSession())
            XCTAssertEqual(SuperTokens.getAccessToken(), "access-2")
        }
    }

    func testPermanentWriteFailureDuringIncompleteRefreshStillClearsSession() throws {
        try forEachIncompleteRefresh(failingWith: errSecDiskFull) { error, _, _ in
            XCTAssertNotNil(error)
            XCTAssertEqual(storedValues(), [:])
        }
    }

    func testPermanentWriteFailureDuringRefreshStillClearsSession() throws {
        for failedWrite in 0..<5 {
            reset()
            try startWithReleasedSession()
            respond = { _ in
                var updates = 0
                self.keychain.onOperation = { operation, _ in
                    guard operation == .update else { return nil }
                    updates += 1
                    return updates > failedWrite ? errSecDiskFull : nil
                }
                return (200, self.rotation("1"))
            }
            XCTAssertThrowsError(try SuperTokens.attemptRefreshingSession())
            XCTAssertEqual(storedValues(), [:])
            XCTAssertFalse(SuperTokens.doesSessionExist())
        }
    }

    func testRejectedRefreshStillEndsSessionWhileLocked() throws {
        try startWithReleasedSession()
        respond = { _ in
            self.keychain.state = .locked
            return (401, [:])
        }
        XCTAssertThrowsError(try SuperTokens.attemptRefreshingSession())
        XCTAssertEqual(storedValues(), [:])
        XCTAssertEqual(events, [.UNAUTHORISED])
    }

    // MARK: Sign-out and replacement

    func testSignOutAndLocalClearWorkWhileLocked() throws {
        try startWithReleasedSession()
        keychain.state = .locked
        respond = { _ in (200, ["front-token": "remove"]) }
        XCTAssertNil(signOut())
        XCTAssertEqual(storedValues(), [:])
        XCTAssertEqual(events, [.SIGN_OUT])

        reset()
        try startWithReleasedSession(state: .notUnlockedSinceRestart)
        XCTAssertTrue(SuperTokens.clearSessionLocally())
        XCTAssertEqual(storedValues(), [:])
    }

    func testReplacingSessionWhileUnavailableKeepsCurrentSession() throws {
        try startWithReleasedSession(state: .locked)
        let generation = SuperTokens.getSessionSnapshot().generation
        XCTAssertFalse(SuperTokens.installSession(accessToken: "access-new", refreshToken: "refresh-new", frontToken: front("new", user: "other")))

        keychain.state = .unlocked
        XCTAssertEqual(storedValues(), session())
        XCTAssertEqual(SuperTokens.getSessionSnapshot().generation, generation)
        XCTAssertTrue(SuperTokens.installSession(accessToken: "access-new", refreshToken: "refresh-new", frontToken: front("new", user: "other")))
        XCTAssertEqual(try SuperTokens.getUserId(), "other")
    }

    func testPartlyReplacedSessionIsNeverMixedWithThePreviousOne() throws {
        let replacements: [() -> Void] = [
            { XCTAssertFalse(SuperTokens.installSession(accessToken: "access-new", refreshToken: "refresh-new", frontToken: self.front("new", user: "other"))) },
            { XCTAssertNotNil(self.send("/login").error) }
        ]
        for replace in replacements {
            reset()
            try startWithReleasedSession()
            respond = { _ in (200, ["st-access-token": "access-new", "st-refresh-token": "refresh-new", "front-token": self.front("new", user: "other")]) }
            keychain.onOperation = { operation, account in
                operation == .update && account == self.accessKey ? errSecInteractionNotAllowed : nil
            }
            replace()
            XCTAssertEqual(storedValues(), [:])
            XCTAssertEqual(events, [])
        }
    }
}

/// Unlike `SystemKeychainClient`, accepts queries that return only data, as v0.5.4 sends.
private struct RawKeychain: KeychainClient {
    static func accessibility(service: String, account: String) -> String? {
        var result: AnyObject?
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnAttributes as String: true]
        SecItemCopyMatching(query as CFDictionary, &result)
        return (result as? [String: Any])?[kSecAttrAccessible as String] as? String
    }

    func get(_ query: [String: Any]) -> (status: OSStatus, data: Data?, accessibility: String?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data, nil)
    }
    func set(_ query: [String: Any]) -> OSStatus { SecItemAdd(query as CFDictionary, nil) }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { SecItemUpdate(query as CFDictionary, attributes as CFDictionary) }
    func remove(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}
