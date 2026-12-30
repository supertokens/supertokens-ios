import XCTest
@testable import SuperTokensIOS

private final class ReliabilityStorage: TokenStorage {
    private var values: [String: String] = [:]
    func get(_ name: String) -> String? { values[name] }
    func set(_ name: String, value: String) -> Bool { values[name] = value; return true }
    func remove(_ name: String) -> Bool { values.removeValue(forKey: name); return true }
}

/// Holds every request the SDK sends until the test answers it, so response order is explicit.
private final class HeldTransport {
    struct Call {
        let request: URLRequest
        let completion: SuperTokensURLProtocol.NetworkCompletion

        func respond(_ status: Int = 200, _ headers: [String: String] = [:]) {
            completion(Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers), nil)
        }

        func fail(_ code: URLError.Code) { completion(nil, nil, URLError(code)) }
    }

    private let condition = NSCondition()
    private var pending: [Call] = []
    private var counts: [String: Int] = [:]

    func execute(_ request: URLRequest, _ completion: @escaping SuperTokensURLProtocol.NetworkCompletion) {
        condition.lock()
        pending.append(Call(request: request, completion: completion))
        counts[request.url!.path, default: 0] += 1
        condition.broadcast()
        condition.unlock()
    }

    func next(_ path: String, file: StaticString = #filePath, line: UInt = #line) throws -> Call {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(3)
        while true {
            if let index = pending.firstIndex(where: { $0.request.url?.path == path }) { return pending.remove(at: index) }
            guard condition.wait(until: deadline) else {
                XCTFail("No request to \(path)", file: file, line: line)
                throw URLError(.timedOut)
            }
        }
    }

    func count(_ path: String) -> Int {
        condition.lock()
        defer { condition.unlock() }
        return counts[path] ?? 0
    }
}

final class RefreshReliabilityTests: XCTestCase {
    private let refreshPath = "/auth/session/refresh"
    private var transport: HeldTransport!
    private let eventsLock = NSLock()
    private var recorded: [EventType] = []
    private var postHooks = 0

    private var events: [EventType] {
        eventsLock.lock()
        defer { eventsLock.unlock() }
        return recorded
    }

    private func start(_ method: SuperTokensTokenTransferMethod = .header) throws {
        SuperTokens.resetForTests()
        transport = HeldTransport()
        recorded = []
        postHooks = 0
        try SuperTokens.initialize(apiDomain: "https://api.example.com", tokenTransferMethod: method, eventHandler: { event in
            self.eventsLock.lock()
            self.recorded.append(event)
            self.eventsLock.unlock()
        }, postAPIHook: { _, _, _ in self.postHooks += 1 })
        SDKStorage.setTokenStorageForTests(ReliabilityStorage())
        SuperTokensURLProtocol.networkRequestExecutor = transport.execute
    }

    override func tearDown() {
        SuperTokens.resetForTests()
        super.tearDown()
    }

    private func front(_ payload: String, user: String = "user") -> String {
        try! JSONSerialization.data(withJSONObject: ["uid": user, "ate": 9_999_999_999_999, "up": ["value": payload]], options: .sortedKeys).base64EncodedString()
    }

    private func installHeaderSession() {
        XCTAssertTrue(SuperTokens.installSession(accessToken: "access-0", refreshToken: "refresh-0", frontToken: front("0")))
    }

    /// Cookie sessions keep their tokens in the cookie jar; only the front and anti-CSRF tokens reach SDK storage.
    private func installCookieSession() {
        let response = HTTPURLResponse(url: URL(string: "https://api.example.com/login")!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["front-token": front("0"), "anti-csrf": "csrf-0"])!
        XCTAssertTrue(Utils.saveTokenFromHeaders(httpResponse: response))
    }

    private func rotation(_ id: String) -> [String: String] {
        ["st-access-token": "access-\(id)", "st-refresh-token": "refresh-\(id)", "front-token": front(id)]
    }

    private func accessOnly(_ id: String) -> [String: String] {
        ["st-access-token": "access-\(id)", "front-token": front(id)]
    }

    private final class Refresh {
        let finished = XCTestExpectation(description: "refresh finished")
        var result: Result<Bool, Error>?
    }

    private func beginRefresh() throws -> (outcome: Refresh, call: HeldTransport.Call) {
        let outcome = Refresh()
        DispatchQueue.global().async {
            outcome.result = Result { try SuperTokens.attemptRefreshingSession() }
            outcome.finished.fulfill()
        }
        return (outcome, try transport.next(refreshPath))
    }

    private func addAppBearerTokenInPreAPIHook() {
        SuperTokens.config!.preAPIHook = { _, request in
            var request = request
            request.setValue("Bearer gateway", forHTTPHeaderField: "Authorization")
            return request
        }
    }

    private func beginRequest(_ path: String = "/protected", bearer: String? = nil) throws -> HeldTransport.Call {
        var request = URLRequest(url: URL(string: "https://api.example.com\(path)")!)
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        SuperTokensURLProtocol(request: request, cachedResponse: nil, client: nil).makeRequest()
        return try transport.next(path)
    }

    private func assertRefreshed(_ outcome: Refresh, file: StaticString = #filePath, line: UInt = #line) {
        wait(for: [outcome.finished], timeout: 3)
        guard case .success(true) = outcome.result else {
            return XCTFail("Expected a successful refresh, got \(String(describing: outcome.result))", file: file, line: line)
        }
    }

    private func assertRefreshFailed(_ outcome: Refresh, file: StaticString = #filePath, line: UInt = #line) {
        wait(for: [outcome.finished], timeout: 3)
        guard case .failure = outcome.result else {
            return XCTFail("Expected a refresh error, got \(String(describing: outcome.result))", file: file, line: line)
        }
    }

    private func assertStored(access: String?, refresh: String?, front: String?, file: StaticString = #filePath, line: UInt = #line) {
        let snapshot = SuperTokens.getSessionSnapshot()
        XCTAssertEqual(snapshot.accessToken, access, file: file, line: line)
        XCTAssertEqual(snapshot.refreshToken, refresh, file: file, line: line)
        XCTAssertEqual(snapshot.frontToken, front, file: file, line: line)
    }

    // MARK: Overlapping responses

    func testRefreshOvertakenByAccessOnlyResponseStillSavesRefreshToken() throws {
        try start()
        installHeaderSession()
        let generation = SuperTokens.getSessionSnapshot().generation
        let refresh = try beginRefresh()
        try beginRequest().respond(200, accessOnly("updated"))
        refresh.call.respond(200, rotation("1"))

        assertRefreshed(refresh.outcome)
        assertStored(access: "access-updated", refresh: "refresh-1", front: front("updated"))
        XCTAssertEqual(SuperTokens.getSessionSnapshot().generation, generation)
        XCTAssertEqual(events, [.ACCESS_TOKEN_PAYLOAD_UPDATED, .REFRESH_SESSION])

        let next = try beginRefresh()
        XCTAssertEqual(next.call.request.value(forHTTPHeaderField: "Authorization"), "Bearer refresh-1")
        next.call.respond(200, rotation("2"))
        assertRefreshed(next.outcome)
        assertStored(access: "access-2", refresh: "refresh-2", front: front("2"))
    }

    func testAccessOnlyResponseFinishingAfterRefreshKeepsNewRefreshToken() throws {
        try start()
        installHeaderSession()
        let refresh = try beginRefresh()
        let request = try beginRequest()
        refresh.call.respond(200, rotation("1"))
        assertRefreshed(refresh.outcome)
        request.respond(200, accessOnly("updated"))

        assertStored(access: "access-updated", refresh: "refresh-1", front: front("updated"))
    }

    func testAccessOnlyResponseFromBeforeRefreshCannotReplaceRefreshedTokens() throws {
        try start()
        installHeaderSession()
        let request = try beginRequest()
        let refresh = try beginRefresh()
        refresh.call.respond(200, rotation("1"))
        assertRefreshed(refresh.outcome)
        request.respond(200, accessOnly("older"))

        assertStored(access: "access-1", refresh: "refresh-1", front: front("1"))
    }

    func testOlderRefreshCannotReplaceNewerRefreshToken() throws {
        try start()
        installHeaderSession()
        let older = try beginRefresh()
        try beginRequest(refreshPath).respond(200, rotation("2"))
        older.call.respond(200, rotation("1"))

        assertRefreshed(older.outcome)
        assertStored(access: "access-2", refresh: "refresh-2", front: front("2"))
    }

    func testOvertakenCookieRefreshKeepsFrontAndAntiCSRFTokensPairedWithItsCookies() throws {
        try start(.cookie)
        installCookieSession()
        let refresh = try beginRefresh()
        try beginRequest().respond(200, ["front-token": front("updated")])
        refresh.call.respond(200, ["front-token": front("1"), "anti-csrf": "csrf-1"])

        assertRefreshed(refresh.outcome)
        assertStored(access: nil, refresh: nil, front: front("1"))
        XCTAssertEqual(SuperTokens.getAntiCSRF(), "csrf-1")
    }

    func testOvertakenRefreshIsIgnoredAfterSessionIsReplacedOrCleared() throws {
        for replace in [true, false] {
            try start()
            installHeaderSession()
            let refresh = try beginRefresh()
            try beginRequest().respond(200, accessOnly("updated"))
            if replace {
                XCTAssertTrue(SuperTokens.installSession(accessToken: "access-new", refreshToken: "refresh-new", frontToken: front("new", user: "other")))
            } else {
                XCTAssertTrue(SuperTokens.clearSessionLocally())
            }
            let expected = SuperTokens.getSessionSnapshot()
            let expectedEvents = events
            refresh.call.respond(200, rotation("1"))
            wait(for: [refresh.outcome.finished], timeout: 3)

            XCTAssertEqual(SuperTokens.getSessionSnapshot(), expected)
            XCTAssertEqual(events, expectedEvents)
        }
    }

    func testRejectedRefreshClearsSessionEvenWhenOvertaken() throws {
        try start()
        installHeaderSession()
        let refresh = try beginRefresh()
        try beginRequest().respond(200, accessOnly("updated"))
        refresh.call.respond(401, ["front-token": "remove"])
        wait(for: [refresh.outcome.finished], timeout: 3)

        assertStored(access: nil, refresh: nil, front: nil)
        XCTAssertEqual(events, [.ACCESS_TOKEN_PAYLOAD_UPDATED, .UNAUTHORISED])
    }

    // MARK: Incomplete responses

    /// Fails unless the stored refresh token is the one sent by the next refresh, which then succeeds.
    private func assertNextRefreshSends(_ refreshToken: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let next = try beginRefresh()
        XCTAssertEqual(next.call.request.value(forHTTPHeaderField: "Authorization"), "Bearer \(refreshToken)", file: file, line: line)
        next.call.respond(200, rotation("next"))
        assertRefreshed(next.outcome, file: file, line: line)
        assertStored(access: "access-next", refresh: "refresh-next", front: front("next"), file: file, line: line)
    }

    func testHeaderRefreshWithoutNewRefreshTokenChangesNothing() throws {
        for headers in [accessOnly("1"), ["st-access-token": "access-1"], [:]] {
            try start()
            installHeaderSession()
            let before = SuperTokens.getSessionSnapshot()
            let refresh = try beginRefresh()
            refresh.call.respond(200, headers)

            assertRefreshFailed(refresh.outcome)
            XCTAssertEqual(SuperTokens.getSessionSnapshot(), before, "\(headers)")
            XCTAssertEqual(events, [], "\(headers)")
            XCTAssertEqual(postHooks, 0, "\(headers)")
            try assertNextRefreshSends("refresh-0")
        }
    }

    private var incompleteRotations: [(headers: [String: String], access: String)] {
        [
            (["st-refresh-token": "refresh-1"], "access-0"),
            (["st-refresh-token": "refresh-1", "front-token": front("1")], "access-0"),
            (["st-refresh-token": "refresh-1", "st-access-token": "access-1"], "access-1"),
            (["st-refresh-token": "refresh-1", "st-access-token": "access-1", "front-token": "malformed"], "access-1")
        ]
    }

    func testIncompleteHeaderRefreshKeepsNewRefreshTokenButFails() throws {
        for status in [200, 500] {
            for (headers, access) in incompleteRotations {
                try start()
                installHeaderSession()
                let generation = SuperTokens.getSessionSnapshot().generation
                let refresh = try beginRefresh()
                refresh.call.respond(status, headers)

                assertRefreshFailed(refresh.outcome)
                assertStored(access: access, refresh: "refresh-1", front: front("0"))
                XCTAssertEqual(SuperTokens.getSessionSnapshot().generation, generation, "\(status) \(headers)")
                XCTAssertEqual(events, [], "\(status) \(headers)")
                XCTAssertEqual(postHooks, 0, "\(status) \(headers)")
                try assertNextRefreshSends("refresh-1")
            }
        }
    }

    func testDirectIncompleteHeaderRefreshKeepsNewRefreshToken() throws {
        for (headers, access) in incompleteRotations {
            try start()
            installHeaderSession()
            try beginRequest(refreshPath, bearer: "refresh-0").respond(200, headers)

            assertStored(access: access, refresh: "refresh-1", front: front("0"))
            XCTAssertEqual(events, [])
            try assertNextRefreshSends("refresh-1")
        }
    }

    func testOvertakenIncompleteRefreshKeepsLaterAccessToken() throws {
        for (headers, _) in incompleteRotations {
            try start()
            installHeaderSession()
            let refresh = try beginRefresh()
            try beginRequest().respond(200, accessOnly("updated"))
            refresh.call.respond(200, headers)

            assertRefreshFailed(refresh.outcome)
            assertStored(access: "access-updated", refresh: "refresh-1", front: front("updated"))
            XCTAssertEqual(events, [.ACCESS_TOKEN_PAYLOAD_UPDATED])
        }
    }

    func testOlderRefreshCannotReplaceRefreshTokenFromIncompleteResponse() throws {
        for older in [rotation("older"), ["st-refresh-token": "refresh-older"], ["st-refresh-token": "refresh-older", "front-token": front("older", user: "other")]] {
            try start()
            installHeaderSession()
            let refresh = try beginRefresh()
            try beginRequest(refreshPath, bearer: "refresh-0").respond(200, ["st-refresh-token": "refresh-1"])
            refresh.call.respond(200, older)
            wait(for: [refresh.outcome.finished], timeout: 3)

            assertStored(access: "access-0", refresh: "refresh-1", front: front("0"))
        }
    }

    func testIncompleteRefreshIsIgnoredAfterSessionIsReplacedOrCleared() throws {
        for (headers, _) in incompleteRotations {
            for replace in [true, false] {
                try start()
                installHeaderSession()
                let refresh = try beginRefresh()
                if replace {
                    XCTAssertTrue(SuperTokens.installSession(accessToken: "access-new", refreshToken: "refresh-new", frontToken: front("new", user: "other")))
                } else {
                    XCTAssertTrue(SuperTokens.clearSessionLocally())
                }
                let expected = SuperTokens.getSessionSnapshot()
                let expectedEvents = events
                refresh.call.respond(200, headers)
                wait(for: [refresh.outcome.finished], timeout: 3)

                XCTAssertEqual(SuperTokens.getSessionSnapshot(), expected)
                XCTAssertEqual(events, expectedEvents)
            }
        }
    }

    func testSessionEndClearsSessionDespiteNewRefreshToken() throws {
        for (status, headers, event) in [
            (401, ["st-refresh-token": "refresh-1", "st-access-token": "access-1"], EventType.UNAUTHORISED),
            (401, ["st-refresh-token": "refresh-1", "front-token": "remove"], .UNAUTHORISED),
            (200, ["st-refresh-token": "refresh-1", "front-token": "remove"], .SIGN_OUT)
        ] {
            try start()
            installHeaderSession()
            let refresh = try beginRefresh()
            refresh.call.respond(status, headers)
            wait(for: [refresh.outcome.finished], timeout: 3)

            assertStored(access: nil, refresh: nil, front: nil)
            XCTAssertEqual(events, [event])
        }
    }

    func testCookieRefreshDoesNotRequireTokenHeaders() throws {
        // The access token header is sent when the backend enables exposeAccessTokenToFrontendInCookieBasedAuth.
        for headers in [["front-token": front("1")], accessOnly("1")] {
            try start(.cookie)
            installCookieSession()
            let refresh = try beginRefresh()
            XCTAssertNil(refresh.call.request.value(forHTTPHeaderField: "Authorization"))
            refresh.call.respond(200, headers)

            assertRefreshed(refresh.outcome)
            assertStored(access: headers["st-access-token"], refresh: nil, front: front("1"))
            XCTAssertEqual(events, [.ACCESS_TOKEN_PAYLOAD_UPDATED, .REFRESH_SESSION])
        }
    }

    func testCookieRefreshSucceedsWhenAppSuppliesItsOwnBearerToken() throws {
        for headers in [["front-token": front("1")], accessOnly("1"), [:]] {
            try start(.cookie)
            installCookieSession()
            addAppBearerTokenInPreAPIHook()
            let refresh = try beginRefresh()
            XCTAssertEqual(refresh.call.request.value(forHTTPHeaderField: "Authorization"), "Bearer gateway")
            refresh.call.respond(200, headers)

            assertRefreshed(refresh.outcome)
            assertStored(access: headers["st-access-token"], refresh: nil, front: headers["front-token"] ?? front("0"))
            XCTAssertEqual(events.last, .REFRESH_SESSION)
        }
    }

    func testDirectCookieRefreshIsSavedWhenAppSuppliesItsOwnBearerToken() throws {
        try start(.cookie)
        installCookieSession()
        try beginRequest(refreshPath, bearer: "gateway").respond(200, accessOnly("1"))

        assertStored(access: "access-1", refresh: nil, front: front("1"))
    }

    func testDirectHeaderRefreshMissingItsRefreshTokenIsNotSaved() throws {
        try start()
        installHeaderSession()
        let before = SuperTokens.getSessionSnapshot()
        try beginRequest(refreshPath, bearer: "refresh-0").respond(200, accessOnly("1"))
        XCTAssertEqual(SuperTokens.getSessionSnapshot(), before)

        try beginRequest(refreshPath, bearer: "refresh-0").respond(200, rotation("2"))
        assertStored(access: "access-2", refresh: "refresh-2", front: front("2"))
    }

    // The backend answers 200 without any tokens after clearing duplicate cookies from an older cookie domain.
    func testCookieRefreshWithoutAnyTokensDoesNotReportSignOut() throws {
        try start(.cookie)
        installCookieSession()
        let before = SuperTokens.getSessionSnapshot()
        let refresh = try beginRefresh()
        refresh.call.respond(200)

        assertRefreshed(refresh.outcome)
        XCTAssertEqual(SuperTokens.getSessionSnapshot(), before)
        XCTAssertEqual(events, [.REFRESH_SESSION])
    }

    // The backend blanks the header tokens when it moves a session to cookies, and then sets the access token
    // again if exposeAccessTokenToFrontendInCookieBasedAuth is enabled. Proxies may drop the blank headers.
    func testRefreshCanMoveHeaderSessionToCookies() throws {
        let cases: [(headers: [String: String], access: String?, refresh: String?)] = [
            (["st-access-token": "", "st-refresh-token": ""], nil, nil),
            (["st-access-token": "access-1", "st-refresh-token": ""], "access-1", nil),
            ([:], "access-0", "refresh-0")
        ]
        for (headers, access, refreshToken) in cases {
            try start(.cookie)
            installHeaderSession()
            let refresh = try beginRefresh()
            refresh.call.respond(200, headers.merging(["front-token": front("1")]) { $1 })

            assertRefreshed(refresh.outcome)
            assertStored(access: access, refresh: refreshToken, front: front("1"))
        }
    }

    // MARK: Failed refreshes

    func testServerErrorAndTimeoutKeepSessionWithoutEvents() throws {
        for method in [SuperTokensTokenTransferMethod.header, .cookie] {
            for respond in [{ $0.respond(503) }, { $0.fail(.timedOut) }] as [(HeldTransport.Call) -> Void] {
                try start(method)
                if method == .header { installHeaderSession() } else { installCookieSession() }
                let before = SuperTokens.getSessionSnapshot()
                let refresh = try beginRefresh()
                respond(refresh.call)

                assertRefreshFailed(refresh.outcome)
                XCTAssertEqual(SuperTokens.getSessionSnapshot(), before)
                XCTAssertEqual(events, [])
            }
        }
    }

    func testUnauthorisedRefreshClearsSessionAndReportsItOnce() throws {
        for method in [SuperTokensTokenTransferMethod.header, .cookie] {
            for headers in [[:], ["front-token": "remove"]] {
                try start(method)
                if method == .header { installHeaderSession() } else { installCookieSession() }
                let refresh = try beginRefresh()
                refresh.call.respond(401, headers)
                wait(for: [refresh.outcome.finished], timeout: 3)

                assertStored(access: nil, refresh: nil, front: nil)
                XCTAssertFalse(SuperTokens.doesSessionExist())
                XCTAssertEqual(events, [.UNAUTHORISED])
            }
        }
    }

    // MARK: Concurrent callers

    func testConcurrentCallersShareOneOvertakenRefresh() throws {
        try start()
        installHeaderSession()
        let requests = try (0..<4).map { try beginRequest("/protected/\($0)") }
        requests.forEach { $0.respond(401) }
        let refresh = try transport.next(refreshPath)
        try beginRequest().respond(200, accessOnly("updated"))
        refresh.respond(200, rotation("1"))

        for index in 0..<4 {
            let retry = try transport.next("/protected/\(index)")
            XCTAssertEqual(retry.request.value(forHTTPHeaderField: "Authorization"), "Bearer access-updated")
            retry.respond()
        }
        XCTAssertEqual(transport.count(refreshPath), 1)
        assertStored(access: "access-updated", refresh: "refresh-1", front: front("updated"))
    }
}
