/* Copyright (c) 2020, VRAI Labs and/or its affiliates. All rights reserved.
 *
 * This software is licensed under the Apache License, Version 2.0 (the
 * "License") as published by the Apache Software Foundation.
 *
 * You may not use this file except in compliance with the License. You may
 * obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
 * WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
 * License for the specific language governing permissions and limitations
 * under the License.
 */

import Foundation

/// A coherent, non-refreshing read of local credentials. Never log this value.
/// Generation is process-local; it identifies session ownership, not token rotations.
public struct SessionSnapshot: Equatable {
    public let generation: UInt64
    public let accessToken: String?
    public let refreshToken: String?
    public let frontToken: String?
    public let antiCSRFToken: String?
    public let lastAccessTokenUpdate: String?

    /// Local presence only, not proof of server validity or unexpired credentials.
    public var sessionExists: Bool {
        guard let frontToken, lastAccessTokenUpdate != nil else { return false }
        return FrontToken.isWellFormed(frontToken)
    }
}

public enum EventType {
    case SIGN_OUT
    case REFRESH_SESSION
    case SESSION_CREATED
    case ACCESS_TOKEN_PAYLOAD_UPDATED
    case UNAUTHORISED
}

/// The process-local ownership generation after an accepted lifecycle transition.
public struct SessionLifecycleEvent {
    public let type: EventType
    public let generation: UInt64
}

public enum APIAction {
    case SIGN_OUT
    case REFRESH_SESSION
}

public class SuperTokens {
    static var sessionExpiryStatusCode = 401
    static var isInitCalled = false
    static var refreshTokenUrl: String = ""
    static var signOutUrl: String = ""
    static var rid: String = ""
    static var config: NormalisedInputType? = nil
    internal static var signOutRequestExecutor: SuperTokensURLProtocol.NetworkRequestExecutor = executeSignOutRequest

    private static func executeSignOutRequest(_ request: URLRequest, completion: @escaping SuperTokensURLProtocol.NetworkCompletion) {
        let sessionConfiguration = URLSessionConfiguration.default
        sessionConfiguration.protocolClasses?.insert(SuperTokensURLProtocol.self, at: 0)
        URLSession(configuration: sessionConfiguration)
            .dataTask(with: request, completionHandler: completion)
            .resume()
    }
    
    
    internal static func resetForTests() {
        SessionStateCoordinator.resetForTests()
        SuperTokensURLProtocol.resetForTests()
        signOutRequestExecutor = executeSignOutRequest
        _ = FrontToken.removeToken()
        _ = AntiCSRF.removeToken()
        _ = SDKStorage.clearSessionStorage()
        SuperTokens.isInitCalled = false
    }
    
    public static func initialize(apiDomain: String, apiBasePath: String? = nil, sessionExpiredStatusCode: Int? = nil, sessionTokenBackendDomain: String? = nil,  maxRetryAttemptsForSessionRefresh: Int? = nil, tokenTransferMethod: SuperTokensTokenTransferMethod? = nil, userDefaultsSuiteName: String? = nil, keychainAccessGroup: String? = nil, eventHandler: ((EventType) -> Void)? = nil, preAPIHook: ((APIAction, URLRequest) -> URLRequest)? = nil, postAPIHook: ((APIAction, URLRequest, URLResponse?) -> Void)? = nil) throws {
        if SuperTokens.isInitCalled {
            return;
        }
        
        SuperTokens.config = try NormalisedInputType.normaliseInputType(apiDomain: apiDomain, apiBasePath: apiBasePath, sessionExpiredStatusCode: sessionExpiredStatusCode, maxRetryAttemptsForSessionRefresh: maxRetryAttemptsForSessionRefresh, sessionTokenBackendDomain: sessionTokenBackendDomain, tokenTransferMethod: tokenTransferMethod, eventHandler: eventHandler, preAPIHook: preAPIHook, postAPIHook: postAPIHook, userDefaultsSuiteName: userDefaultsSuiteName, keychainAccessGroup: keychainAccessGroup)
        
        guard let _config: NormalisedInputType = SuperTokens.config else {
            throw SuperTokensError.initError(message: "Error initialising SuperTokens")
        }
        
        SuperTokens.refreshTokenUrl = _config.apiDomain + _config.apiBasePath + "/session/refresh"
        SuperTokens.signOutUrl = _config.apiDomain + _config.apiBasePath + "/signout"
        SuperTokens.rid = "session"
        if _config.userDefaultsSuiteName != nil && _config.keychainAccessGroup == nil {
            print("SuperTokens: userDefaultsSuiteName only migrates legacy UserDefaults values. Use keychainAccessGroup to share sessions with app extensions after migration.")
        }

        guard SDKStorage.configure(userDefaultsSuiteName: _config.userDefaultsSuiteName, keychainAccessGroup: _config.keychainAccessGroup, apiDomain: _config.apiDomain, apiBasePath: _config.apiBasePath) else {
            throw SuperTokensError.initError(message: "Could not access Keychain with the configured access group")
        }
        SuperTokens.isInitCalled = true
    }
    
    /// Returns true if a session is stored but can't be read until the device is unlocked.
    /// `getAccessToken()` returns nil in that case, and throwing methods report the reason.
    public static func doesSessionExist() -> Bool {
        let sessionSnapshot = SessionStateCoordinator.snapshot {
            (tokenInfo: FrontToken.getToken(), localState: Utils.getLocalSessionState())
        }
        let tokenInfo = sessionSnapshot.value.tokenInfo
        
        if tokenInfo == nil {
            return sessionSnapshot.isStorageUnavailable
        }
        
        let currentTimeInMillis: Int = Int(Date().timeIntervalSince1970 * 1000)
        
        if let accessTokenExpiry: Int = tokenInfo!["ate"] as? Int, accessTokenExpiry < currentTimeInMillis {
            guard SDKStorage.canUpdateSession() else { return true }

            let executionSemaphore = DispatchSemaphore(value: 0)
            var shouldRetry: Bool = false
            var error: Error?
            SuperTokensURLProtocol.onUnauthorisedResponse(preRequestLocalSessionState: sessionSnapshot.value.localState, expectedGeneration: sessionSnapshot.generation, callback: { unauthResponse in
                
                if unauthResponse.status == .API_ERROR {
                    error = unauthResponse.error
                }
                
                shouldRetry = unauthResponse.status == .RETRY
                executionSemaphore.signal()
                
            })
            
            executionSemaphore.wait()

            // Here we dont throw the error and instead return false, because
            // otherwise users would have to use a try catch just to call doesSessionExist
            if error != nil {
                return false
            }

            if !SessionStateCoordinator.isCurrent(sessionSnapshot.generation) {
                return doesSessionExist()
            }
            
            return shouldRetry
        }
        
        return true
    }
    
    public static func signOut(completionHandler: @escaping (Error?) -> Void) {
        let generation = SessionStateCoordinator.snapshot { () }.generation
        let sessionExists = doesSessionExist()

        guard SDKStorage.canUpdateSession() else {
            completionHandler(SDKStorage.unavailableError)
            return
        }

        if !sessionExists {
            SessionStateCoordinator.emitLifecycle(.SIGN_OUT, expectedGeneration: generation)
            completionHandler(nil)
            return
        }

        guard SessionStateCoordinator.isCurrent(generation) else {
            completionHandler(nil)
            return
        }
        
        guard let url: URL = URL(string: SuperTokens.signOutUrl) else {
            completionHandler(SuperTokensError.initError(message: "Please provide a valid apiDomain and apiBasePath"))
            return
        }
        
        var signOutRequest = URLRequest(url: url)
        signOutRequest.httpMethod = "POST"
        signOutRequest.addValue(SuperTokens.rid, forHTTPHeaderField: "rid")
        
        signOutRequest = SuperTokens.config!.preAPIHook(.SIGN_OUT, signOutRequest)
        let pinnedRequest = (signOutRequest as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        let ownership = SignOutOwnership()
        URLProtocol.setProperty(generation, forKey: SuperTokensURLProtocol.signOutGenerationKey, in: pinnedRequest)
        URLProtocol.setProperty(ownership, forKey: SuperTokensURLProtocol.signOutOwnershipKey, in: pinnedRequest)
        signOutRequest = pinnedRequest.copy() as! URLRequest

        guard SessionStateCoordinator.isCurrent(generation) else {
            completionHandler(nil)
            return
        }
        
        let executionSemaphore = DispatchSemaphore(value: 0)
        
        signOutRequestExecutor(signOutRequest, {
            data, response, error in

            if !SessionStateCoordinator.isCurrent(ownership.currentGeneration(or: generation)) {
                completionHandler(nil)
                executionSemaphore.signal()
                return
            }

            if let error = error {
                completionHandler(error)
                executionSemaphore.signal()
                return
            }
            
            if let httpResponse: HTTPURLResponse = response as? HTTPURLResponse {
                if httpResponse.statusCode == SuperTokens.config!.sessionExpiredStatusCode {
                    // The requested session is already invalid, absent, or was replaced
                    // while this request was in flight. In each case the original session
                    // is signed out, so resolve without mutating any replacement session.
                    completionHandler(nil)
                    executionSemaphore.signal()
                    return
                }
                
                if httpResponse.statusCode >= 300 {
                    completionHandler(SuperTokensError.apiError(message: "Sign out failed with response code \(httpResponse.statusCode)"))
                    executionSemaphore.signal()
                    return
                }
                
                SuperTokens.config!.postAPIHook(.SIGN_OUT, signOutRequest, response)
                
                if let _data: Data = data, let jsonResponse: SignOutResponse = try? JSONDecoder().decode(SignOutResponse.self, from: _data) {
                    if jsonResponse.status == "GENERAL_ERROR" {
                        completionHandler(SuperTokensError.generalError(message: jsonResponse.message!))
                        executionSemaphore.signal()
                    } else {
                        completionHandler(nil)
                        executionSemaphore.signal()
                    }
                } else {
                    completionHandler(SuperTokensError.apiError(message: "Invalid sign out response"))
                    executionSemaphore.signal()
                }
            } else {
                completionHandler(nil)
                executionSemaphore.signal()
            }
            
            // we do not send an event here since it's triggered in fireSessionUpdateEventsIfNecessary.
        })
    }
    
    public static func attemptRefreshingSession() throws -> Bool {
        if !SuperTokens.isInitCalled {
            throw SuperTokensError.initError(message: "Init function not called")
        }
        
        let sessionSnapshot = SessionStateCoordinator.snapshot { Utils.getLocalSessionState() }
        let shouldRetry = try attemptRefreshingSession(preRequestLocalSessionState: sessionSnapshot.value, expectedGeneration: sessionSnapshot.generation)

        if !SessionStateCoordinator.isCurrent(sessionSnapshot.generation) {
            return doesSessionExist()
        }

        return shouldRetry
    }

    private static func attemptRefreshingSession(preRequestLocalSessionState: LocalSessionState, expectedGeneration: UInt64) throws -> Bool {
        var error: Error?
        let executionSemaphore = DispatchSemaphore(value: 0)
        var shouldRetry: Bool = false
        
        SuperTokensURLProtocol.onUnauthorisedResponse(preRequestLocalSessionState: preRequestLocalSessionState, expectedGeneration: expectedGeneration, callback: {
            unauthResponse in
            
            if unauthResponse.status == .API_ERROR {
                error = unauthResponse.error
            }
            
            shouldRetry = unauthResponse.status == .RETRY
            executionSemaphore.signal()
        })
        
        executionSemaphore.wait()
        
        if error != nil {
            throw error!
        }
        
        return shouldRetry
    }
    
    public static func getUserId() throws -> String {
        let sessionSnapshot = SessionStateCoordinator.snapshot {
            FrontToken.getToken()?["uid"] as? String
        }

        guard let userId = sessionSnapshot.value else {
            if sessionSnapshot.isStorageUnavailable { throw SDKStorage.unavailableError }
            throw SuperTokensError.illegalAccess(message: "No session exists")
        }
        
        return userId
    }
    
    public static func getAccessTokenPayloadSecurely() throws -> [String: Any] {
        let sessionSnapshot = SessionStateCoordinator.snapshot { () -> (tokenInfo: (expiry: Int, payload: [String: Any])?, localState: LocalSessionState) in
            let localState = Utils.getLocalSessionState()
            guard let frontToken = FrontToken.getToken(),
                  let accessTokenExpiry = frontToken["ate"] as? Int,
                  let userPayload = frontToken["up"] as? [String: Any] else {
                return (nil, localState)
            }
            return ((accessTokenExpiry, userPayload), localState)
        }
        let tokenInfo = sessionSnapshot.value.tokenInfo

        guard let tokenInfo else {
            if sessionSnapshot.isStorageUnavailable { throw SDKStorage.unavailableError }
            throw SuperTokensError.illegalAccess(message: "No session exists")
        }
        
        if tokenInfo.expiry < Int(Date().timeIntervalSince1970 * 1000) {
            let retry = try attemptRefreshingSession(preRequestLocalSessionState: sessionSnapshot.value.localState, expectedGeneration: sessionSnapshot.generation)

            if !SessionStateCoordinator.isCurrent(sessionSnapshot.generation) {
                return try getAccessTokenPayloadSecurely()
            }
            
            if retry {
                return try getAccessTokenPayloadSecurely()
            } else {
                throw SuperTokensError.illegalAccess(message: "Could not refresh session")
            }
        }
        
        return tokenInfo.payload
    }
    
    public static func getAccessToken() -> String? {
        guard doesSessionExist() else { return nil }

        return SessionStateCoordinator.snapshot {
            guard Utils.getLocalSessionState().status == .EXISTS else { return nil }
            return Utils.getTokenForHeaderAuth(tokenType: .access)
        }.value
    }

    /// Returns the current raw stored refresh token, or nil. No network, regardless
    /// of session validity.
    ///
    /// - Warning: This exposes a long-lived credential. Unlike `getAccessToken()`,
    ///   it performs no `doesSessionExist()` gate and returns whatever is stored.
    ///   It exists so an out-of-band integration can round-trip a session through
    ///   the SDK's own storage; do not hand the value to anything but the SDK's
    ///   session APIs, and never log or transmit it.
    public static func getRefreshToken() -> String? {
        guard SuperTokens.isInitCalled else { return nil }
        return SessionStateCoordinator.snapshot {
            Utils.getTokenForHeaderAuth(tokenType: .refresh)
        }.value
    }

    /// Returns the current raw front token (base64-encoded JSON), or nil. No network.
    public static func getFrontToken() -> String? {
        guard SuperTokens.isInitCalled else { return nil }
        return SessionStateCoordinator.snapshot {
            SDKStorage.get(SDKStorage.frontTokenKey)
        }.value
    }

    /// Returns the current anti-CSRF token, or nil. No network.
    public static func getAntiCSRF() -> String? {
        guard SuperTokens.isInitCalled else { return nil }
        return SessionStateCoordinator.snapshot {
            SDKStorage.get(SDKStorage.antiCSRFKey)
        }.value
    }

    /// No network. Contains sensitive raw credentials, including the refresh token.
    /// Its values are nil while storage is unavailable, even if `doesSessionExist()` returns true.
    public static func getSessionSnapshot() -> SessionSnapshot {
        return SessionStateCoordinator.sessionSnapshot()
    }

    /// Called synchronously after a local commit, outside the state lock. May reenter
    /// session APIs. Concurrent commits may overtake delivery; use the supplied
    /// generation for conditional writes rather than assuming it is still current.
    @discardableResult
    public static func addSessionListener(_ listener: @escaping (SessionSnapshot) -> Void) -> UUID {
        return SessionStateCoordinator.addListener(listener)
    }

    public static func removeSessionListener(_ id: UUID) {
        SessionStateCoordinator.removeListener(id)
    }

    /// Delivery is outside SDK locks and can arrive after replacement. Use the
    /// event generation with conditional session mutations, not arbitrary UI writes.
    @discardableResult
    public static func addLifecycleListener(_ listener: @escaping (SessionLifecycleEvent) -> Void) -> UUID {
        return SessionStateCoordinator.addLifecycleListener(listener)
    }

    /// Does not cancel a callback already admitted for delivery.
    public static func removeLifecycleListener(_ id: UUID) {
        SessionStateCoordinator.removeLifecycleListener(id)
    }

    /// Compare-and-set install. A mismatch writes nothing and returns false.
    @discardableResult
    public static func installSession(expectedGeneration: UInt64, accessToken: String,
                                      refreshToken: String, frontToken: String,
                                      antiCSRFToken: String? = nil) -> Bool {
        return installSessionIfCurrent(expectedGeneration: expectedGeneration, accessToken: accessToken,
                                       refreshToken: refreshToken, frontToken: frontToken, antiCSRFToken: antiCSRFToken)
    }

    /// Installs a session from tokens obtained OUT OF BAND (e.g. a WKWebView / Hub
    /// magic-link flow) whose responses never traversed `SuperTokensURLProtocol`.
    ///
    /// Reuses the SDK's validated storage writes and rollback, including the
    /// last-access-token-update stamp. No network call.
    ///
    /// Installing a session invalidates responses from requests that started
    /// beforehand, preventing stale response headers from overwriting it.
    ///
    /// `frontToken` is validated (base64-decodable JSON containing `uid`/`ate`/`up`)
    /// before anything is written; a malformed value (including the `"remove"`
    /// sentinel) is rejected rather than stored. Validation is structural only:
    /// tokens are trusted as provided and are not cryptographically verified (a
    /// forged access token is rejected server-side on the next request).
    ///
    /// - Returns: `true` on success. Returns `false` without writing anything if
    ///   `initialize()` has not been called, if `accessToken`/`refreshToken`/
    ///   `frontToken` is empty, if `frontToken` is malformed, or if storage is
    ///   unavailable until the device is unlocked. On any other write
    ///   failure, session storage cleanup is attempted and `false` is returned.
    ///   Storage removal can itself fail (e.g. a locked keychain), so callers must
    ///   not assume a `false` return means storage is empty or a previous session
    ///   was fully removed.
    @discardableResult
    public static func installSession(accessToken: String,
                                      refreshToken: String,
                                      frontToken: String,
                                      antiCSRFToken: String? = nil) -> Bool {
        return installSessionIfCurrent(expectedGeneration: nil, accessToken: accessToken,
                                       refreshToken: refreshToken, frontToken: frontToken, antiCSRFToken: antiCSRFToken)
    }

    private static func installSessionIfCurrent(expectedGeneration: UInt64?, accessToken: String,
                                                refreshToken: String, frontToken: String,
                                                antiCSRFToken: String?) -> Bool {
        guard SuperTokens.isInitCalled else { return false }
        guard !accessToken.isEmpty, !refreshToken.isEmpty, !frontToken.isEmpty else { return false }
        guard FrontToken.isWellFormed(frontToken) else { return false }

        let result = SessionStateCoordinator.performAuthoritativeMutation(expectedGeneration: expectedGeneration) {
            // Intentionally does NOT fire a session-lifecycle event; callers own semantic events.
            guard SDKStorage.canUpdateSession(), Utils.setToken(tokenType: .refresh, value: refreshToken) else {
                SDKStorage.clearAfterFailedWrite()
                return SessionTokenUpdateResult(success: false, shouldFirePayloadUpdated: false, didMutateSession: false, clearsSession: false)
            }
            guard Utils.setToken(tokenType: .access, value: accessToken) else {
                SDKStorage.clearSessionStorage()
                return SessionTokenUpdateResult(success: false, shouldFirePayloadUpdated: false, didMutateSession: true, clearsSession: false)
            }
            let frontTokenResult = FrontToken.setItemWithoutFiringEvent(frontToken: frontToken)
            guard frontTokenResult.success else {
                SDKStorage.clearSessionStorage()
                return SessionTokenUpdateResult(success: false, shouldFirePayloadUpdated: false, didMutateSession: true, clearsSession: false)
            }
            if let antiCSRFToken, !antiCSRFToken.isEmpty {
                let lastUpdate = Utils.getLocalSessionState().lastAccessTokenUpdate
                guard AntiCSRF.setToken(antiCSRFToken: antiCSRFToken,
                                        associatedAccessTokenUpdate: lastUpdate) else {
                    SDKStorage.clearSessionStorage()
                    return SessionTokenUpdateResult(success: false, shouldFirePayloadUpdated: false, didMutateSession: true, clearsSession: false)
                }
            } else {
                // No anti-CSRF token for this session: clear out any stale token left
                // over from a previous session rather than silently inheriting it.
                guard AntiCSRF.removeToken() else {
                    SDKStorage.clearSessionStorage()
                    return SessionTokenUpdateResult(success: false, shouldFirePayloadUpdated: false, didMutateSession: true, clearsSession: false)
                }
            }
            return SessionTokenUpdateResult(success: true, shouldFirePayloadUpdated: frontTokenResult.shouldFirePayloadUpdated, didMutateSession: true, clearsSession: false)
        }

        return result.success
    }

    /// Clears all local session state WITHOUT a network `/signout`. Use when a caller has torn
    /// down the session out of band and needs the SDK's local view invalidated.
    ///
    /// Invalidates responses from requests that started before the clear, so stale
    /// response headers cannot recreate the removed session.
    ///
    /// Intentionally does NOT fire a session-lifecycle event; callers own semantic events.
    ///
    /// - Returns: `true` when local state was cleared; `false` if the SDK has not
    ///   been initialized or storage cleanup failed.
    @discardableResult
    public static func clearSessionLocally() -> Bool {
        return clearSessionIfCurrent(expectedGeneration: nil)
    }

    /// Compare-and-set local clear, without a network request or lifecycle event.
    @discardableResult
    public static func clearSession(expectedGeneration: UInt64) -> Bool {
        return clearSessionIfCurrent(expectedGeneration: expectedGeneration)
    }

    private static func clearSessionIfCurrent(expectedGeneration: UInt64?) -> Bool {
        guard SuperTokens.isInitCalled else { return false }

        return SessionStateCoordinator.performAuthoritativeMutation(expectedGeneration: expectedGeneration) {
            SessionTokenUpdateResult(success: FrontToken.removeToken(), shouldFirePayloadUpdated: false, didMutateSession: true, clearsSession: true)
        }.success
    }
}
