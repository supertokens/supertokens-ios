//
//  SuperTokensURLProtocol.swift
//  SuperTokensSession
//
//  Created by Nemi Shah on 30/09/22.
//

import Foundation

internal final class SignOutOwnership: NSObject {
    private let lock = NSLock()
    private var admittedGeneration: UInt64?

    func admit(_ generation: UInt64) {
        lock.lock()
        admittedGeneration = generation
        lock.unlock()
    }

    func currentGeneration(or original: UInt64) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return admittedGeneration ?? original
    }
}

public class SuperTokensURLProtocol: URLProtocol {
    internal static let signOutGenerationKey = "io.supertokens.session.signout-generation"
    internal static let signOutOwnershipKey = "io.supertokens.session.signout-ownership"
    internal typealias NetworkCompletion = (Data?, URLResponse?, Error?) -> Void
    internal typealias NetworkRequestExecutor = (URLRequest, @escaping NetworkCompletion) -> Void

    private static let readWriteDispatchQueue = DispatchQueue(label: "io.supertokens.session.readwrite", attributes: .concurrent)
    private static let refreshStateQueue = DispatchQueue(label: "io.supertokens.session.refresh")
    private static let refreshApplicationCallbackKey = "io.supertokens.session.refresh.application-callback"
    private static var refreshInProgress = false
    private static var activeRefreshGeneration: UInt64? = nil
    private static var refreshEpoch: UInt64 = 0
    private static var refreshCallbacks: [(UnauthorisedResponse) -> Void] = []
    internal static var networkRequestExecutor: NetworkRequestExecutor = executeNetworkRequest
    private var sessionRefreshAttempts = 0
    
    // Refer to comment in makeRequest to know why this is needed
    private var requestForRetry: NSMutableURLRequest? = nil
    
    override public init(request: URLRequest, cachedResponse: CachedURLResponse?, client: URLProtocolClient?) {
        super.init(request: request, cachedResponse: cachedResponse, client: client)
    }

    private static func executeNetworkRequest(_ request: URLRequest, completion: @escaping NetworkCompletion) {
        URLSession(configuration: URLSessionConfiguration.default)
            .dataTask(with: request, completionHandler: completion)
            .resume()
    }
    
    public override class func canInit(with request: URLRequest) -> Bool {
        if !SuperTokens.isInitCalled {
            // We cannot throw in this function because that would be an invalid override
            // In this case we need to rely on printing instead
            print("SuperTokens Error: SuperTokens.init has not been called")
            return false
        }
        
        // We only return true if we will be intercepting this request,
        // otherwise let normal execution continue
        //
        // NOTE: For iOS we dont check whether the request is being made for refreshing
        // because we use a custom URL session object so this protocol never gets called
        do {
            let doNotDoInterception = !(try Utils.shouldDoInterception(toCheckURL: request.url!.absoluteString, apiDomain: SuperTokens.config!.apiDomain, cookieDomain: SuperTokens.config!.sessionTokenBackendDomain))
            
            if !doNotDoInterception {
                // Returning true means that URLSession will use this class when making the request
                // Note: The system tries to call this function for all registered classes in order of registration
                return true
            }
            
        } catch {
            // No-op
        }
        
        // Returning false means the iOS will not use this class for this request
        return false
    }
    
    public override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }
    
    public override func startLoading() {
        // we have a read write lock here. We take a read lock while making a request and a write lock while refreshing
        // because if we dno't do that, then there may be a race condition where we may read a new id refresh token from storage
        // but the cookies may still be the older ones.
        let requestExecutor = SuperTokensURLProtocol.networkRequestExecutor
        SuperTokensURLProtocol.readWriteDispatchQueue.async {
            self.makeRequest(networkRequestExecutor: requestExecutor)
        }
    }
    
    private func removeAuthHeaderIfMatchesLocalToken(_mutableRequest: NSMutableURLRequest) -> NSMutableURLRequest {
        // .value is case insensitive
        if let originalAuthorizationHeader = _mutableRequest.value(forHTTPHeaderField: "Authorization") {
            let accessToken = Utils.getTokenForHeaderAuth(tokenType: .access)
            let refreshToken = Utils.getTokenForHeaderAuth(tokenType: .refresh)
            
            if accessToken != nil && refreshToken != nil && originalAuthorizationHeader == "Bearer \(accessToken!)" {
                // Removing headers from a request is not case insensitive
                _mutableRequest.setValue(nil, forHTTPHeaderField: "Authorization")
                _mutableRequest.setValue(nil, forHTTPHeaderField: "authorization")
            }
        }
        
        return _mutableRequest
    }
    
    func makeRequest(networkRequestExecutor: NetworkRequestExecutor? = nil, expectedGeneration: UInt64? = nil, onGenerationChange: (() -> Void)? = nil) {
        var mutableRequest = (self.request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        var didAddAuthorizationHeader = false
        var didAddAntiCSRFHeader = false
        var carriesRefreshToken = false
        let requestExecutor = networkRequestExecutor ?? SuperTokensURLProtocol.networkRequestExecutor
        
        // When this function is called for retrying we cannot use the global request
        // because that will not have the modified headers
        if requestForRetry != nil {
            mutableRequest = requestForRetry!
            requestForRetry = nil
        }
        
        let sessionSnapshot = SessionStateCoordinator.requestSnapshot { () -> LocalSessionState in
            mutableRequest = removeAuthHeaderIfMatchesLocalToken(_mutableRequest: mutableRequest)

            let localSessionState = Utils.getLocalSessionState()

            if localSessionState.status == .EXISTS {
                let antiCSRF = AntiCSRF.getToken(associatedAccessTokenUpdate: localSessionState.lastAccessTokenUpdate!)
                if antiCSRF != nil {
                    mutableRequest.setValue(antiCSRF!, forHTTPHeaderField: SuperTokensConstants.antiCSRFHeaderKey)
                    didAddAntiCSRFHeader = true
                }
            }

            if mutableRequest.value(forHTTPHeaderField: "rid") == nil {
                mutableRequest.addValue("anti-csrf", forHTTPHeaderField: "rid")
            }

            let tokenTransferMethod = SuperTokens.config!.tokenTransferMethod
            mutableRequest.setValue(tokenTransferMethod.rawValue, forHTTPHeaderField: "st-auth-mode")

            let hadAuthorizationHeader = mutableRequest.value(forHTTPHeaderField: "Authorization") != nil
            Utils.setAuthorizationHeaderIfRequired(mutableRequest: mutableRequest)
            didAddAuthorizationHeader = !hadAuthorizationHeader && mutableRequest.value(forHTTPHeaderField: "Authorization") != nil
            carriesRefreshToken = Utils.carriesRefreshToken(Utils.getTokenForHeaderAuth(tokenType: .refresh), request: mutableRequest as URLRequest)
            return localSessionState
        }

        let preRequestLocalSessionState = sessionSnapshot.value
        let requestGeneration = sessionSnapshot.generation
        let requestSequence = sessionSnapshot.sequence

        if let generation = URLProtocol.property(forKey: Self.signOutGenerationKey, in: self.request) as? UInt64,
           generation != requestGeneration {
            resolveToUser(data: Data("{\"status\":\"OK\"}".utf8), response: HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil), error: nil)
            return
        }

        if let expectedGeneration, requestGeneration != expectedGeneration {
            onGenerationChange?()
            return
        }

        // Without the stored tokens, the backend would treat a signed-in user as signed out.
        if sessionSnapshot.isStorageUnavailable {
            resolveToUser(data: nil, response: nil, error: SDKStorage.unavailableError)
            return
        }
        
        let apiRequest = mutableRequest.copy() as! URLRequest
        let isRefreshRequest = apiRequest.url?.absoluteString == SuperTokens.refreshTokenUrl
        let isSignOutRequest = apiRequest.url?.absoluteString == SuperTokens.signOutUrl
        let isHeaderRefresh = isRefreshRequest && carriesRefreshToken
        
        // A custom URLSession bypasses this protocol and avoids an interception loop.
        requestExecutor(apiRequest, {
            data, response, error in
            
            if let httpResponse: HTTPURLResponse = response as? HTTPURLResponse {
                let isIncomplete = isHeaderRefresh && Utils.isIncompleteRefresh(httpResponse: httpResponse)
                let saveTokens = { (keepsAccessToken: Bool) -> SessionTokenUpdateResult in
                    Utils.saveTokenFromHeadersWithoutFiringEvent(httpResponse: httpResponse, isRefreshResponse: isRefreshRequest, keepsAccessToken: keepsAccessToken, isIncompleteRefresh: isIncomplete)
                }
                let tokenUpdate = SessionStateCoordinator.applyResponse(
                    expectedGeneration: requestGeneration,
                    requestSequence: requestSequence,
                    allowOutOfOrder: { !isIncomplete && Utils.responseStartsNewSession(httpResponse: httpResponse, isRefreshResponse: isRefreshRequest) },
                    applyOvertakenRefresh: isRefreshRequest ? { saveTokens(true) } : nil
                ) {
                    saveTokens(false)
                }

                if case .failed(let committedGeneration) = tokenUpdate {
                    (URLProtocol.property(forKey: Self.signOutOwnershipKey, in: self.request) as? SignOutOwnership)?.admit(committedGeneration)
                    self.resolveToUser(data: nil, response: nil, error: SuperTokensError.generalError(message: "Could not update session storage"))
                    return
                }

                if case .storageUnavailable = tokenUpdate {
                    self.resolveToUser(data: nil, response: nil, error: SDKStorage.unavailableError)
                    return
                }

                if case .staleGeneration = tokenUpdate {
                    if !isSignOutRequest,
                       httpResponse.statusCode == SuperTokens.config!.sessionExpiredStatusCode,
                       self.sessionRefreshAttempts < SuperTokens.config!.maxRetryAttemptsForSessionRefresh,
                       SuperTokens.getSessionSnapshot().sessionExists {
                        if didAddAuthorizationHeader {
                            mutableRequest.setValue(nil, forHTTPHeaderField: "Authorization")
                        }
                        if didAddAntiCSRFHeader {
                            mutableRequest.setValue(nil, forHTTPHeaderField: SuperTokensConstants.antiCSRFHeaderKey)
                        }
                        self.sessionRefreshAttempts += 1
                        self.requestForRetry = mutableRequest
                        self.makeRequest(networkRequestExecutor: requestExecutor)
                        return
                    }
                    self.resolveToUser(data: data, response: response, error: error)
                    return
                }

                if case .outOfOrder = tokenUpdate,
                   httpResponse.statusCode != SuperTokens.config!.sessionExpiredStatusCode {
                    self.resolveToUser(data: data, response: response, error: error)
                    return
                }

                if case .applied(let shouldFirePayloadUpdated, let committedGeneration) = tokenUpdate {
                    (URLProtocol.property(forKey: Self.signOutOwnershipKey, in: self.request) as? SignOutOwnership)?.admit(committedGeneration)
                    if shouldFirePayloadUpdated {
                        SessionStateCoordinator.emitLifecycle(.ACCESS_TOKEN_PAYLOAD_UPDATED, expectedGeneration: committedGeneration)
                    }

                    if SessionStateCoordinator.isCurrent(committedGeneration) {
                        Utils.fireSessionUpdateEventsIfNecessary(
                            wasLoggedIn: preRequestLocalSessionState.status == .EXISTS,
                            status: httpResponse.statusCode,
                            frontTokenheaderFromResponse: httpResponse.value(forHTTPHeaderField: SuperTokensConstants.frontTokenHeaderKey),
                            generation: committedGeneration
                        )
                    }
                }
                
                if httpResponse.statusCode == SuperTokens.config!.sessionExpiredStatusCode {
                    /**
                    * An API may return a 401 error response even with a valid session, causing a session refresh loop in the interceptor.
                    * To prevent this infinite loop, we break out of the loop after retrying the original request a specified number of times.
                    * The maximum number of retry attempts is defined by maxRetryAttemptsForSessionRefresh config variable.
                    */
                    if self.sessionRefreshAttempts >= SuperTokens.config!.maxRetryAttemptsForSessionRefresh {
                        let errorMessage = "Error: Received 401 response from \(String(describing: apiRequest.url)). After refreshing the session and retrying the request \(SuperTokens.config!.maxRetryAttemptsForSessionRefresh ) times, we still received 401 responses. Maximum session refresh limit reached. Breaking out of the refresh loop. Please investigate your API. Consider increasing maxRetryAttemptsForSessionRefresh in the config if needed."
                        print(errorMessage)
                        self.resolveToUser(data: nil, response: nil, error: SuperTokensError.maxRetryAttemptsReachedForSessionRefresh(message: errorMessage))
                        return
                    }

                    if didAddAuthorizationHeader {
                        mutableRequest.setValue(nil, forHTTPHeaderField: "Authorization")
                        mutableRequest.setValue(nil, forHTTPHeaderField: "authorization")
                    } else {
                        mutableRequest = self.removeAuthHeaderIfMatchesLocalToken(_mutableRequest: mutableRequest)
                    }
                    if didAddAntiCSRFHeader {
                        mutableRequest.setValue(nil, forHTTPHeaderField: SuperTokensConstants.antiCSRFHeaderKey)
                    }
                    SuperTokensURLProtocol.onUnauthorisedResponse(preRequestLocalSessionState: preRequestLocalSessionState, expectedGeneration: requestGeneration, callback: {
                        unauthResponse in
                        
                        self.sessionRefreshAttempts += 1;
                        
                        let retryReplacement = !isSignOutRequest && !SessionStateCoordinator.isCurrent(requestGeneration) && SuperTokens.getSessionSnapshot().sessionExists
                        if unauthResponse.status == .RETRY || retryReplacement {
                            self.requestForRetry = mutableRequest
                            self.makeRequest(
                                networkRequestExecutor: requestExecutor,
                                expectedGeneration: isSignOutRequest ? requestGeneration : nil,
                                onGenerationChange: {
                                    self.resolveToUser(data: data, response: response, error: error)
                                }
                            )
                        } else {                            
                            if unauthResponse.error != nil {
                                self.resolveToUser(data: nil, response: nil, error: unauthResponse.error)
                            } else {
                                self.resolveToUser(data: data, response: response, error: unauthResponse.error)
                            }
                        }
                    })
                } else {                    
                    self.resolveToUser(data: data, response: response, error: error)
                }
            } else {
                self.resolveToUser(data: data, response: response, error: error)
            }
        })
    }
    
    func resolveToUser(data: Data?, response: URLResponse?, error: Error?) {
        // This will call the appropriate callbacks and return the data back to the user
        if error != nil {
            self.client?.urlProtocol(self, didFailWithError: error!)
        }
        
        if data != nil {
            self.client?.urlProtocol(self, didLoad: data!)
        }
        
        if response != nil {
            self.client?.urlProtocol(self, didReceive: response!, cacheStoragePolicy: .notAllowed)
        }
        
        // After everything, we need to call this to indicate to URLSession that this protocol has finished its task
        self.client?.urlProtocolDidFinishLoading(self)
    }
    
    private static func responseForCurrentSession() -> UnauthorisedResponse {
        let current = SessionStateCoordinator.snapshot { Utils.getLocalSessionState() }
        if current.isStorageUnavailable {
            return UnauthorisedResponse(status: .API_ERROR, error: SDKStorage.unavailableError)
        }
        return UnauthorisedResponse(status: current.value.status == .EXISTS ? .RETRY : .SESSION_EXPIRED)
    }

    internal static func runRefreshApplicationCallback<T>(_ body: () -> T) -> T {
        Thread.current.threadDictionary[refreshApplicationCallbackKey] = true
        defer { Thread.current.threadDictionary.removeObject(forKey: refreshApplicationCallbackKey) }
        return body()
    }

    private static func completeRefresh(expectedEpoch: UInt64, _ response: UnauthorisedResponse) {
        refreshStateQueue.async {
            guard refreshInProgress, refreshEpoch == expectedEpoch else { return }
            let callbacks = refreshCallbacks
            refreshCallbacks.removeAll()
            refreshInProgress = false
            activeRefreshGeneration = nil

            DispatchQueue.global().async {
                callbacks.forEach { $0(response) }
            }
        }
    }

    internal static func resetForTests() {
        var callbacks: [(UnauthorisedResponse) -> Void] = []
        refreshStateQueue.sync {
            refreshEpoch &+= 1
            callbacks = refreshCallbacks
            refreshCallbacks.removeAll()
            refreshInProgress = false
            activeRefreshGeneration = nil
        }

        let response = UnauthorisedResponse(status: .API_ERROR, error: SuperTokensError.generalError(message: "Session refresh reset during testing"))
        callbacks.forEach { $0(response) }
        networkRequestExecutor = executeNetworkRequest
    }

    static func onUnauthorisedResponse(preRequestLocalSessionState: LocalSessionState, expectedGeneration: UInt64, callback: @escaping (UnauthorisedResponse) -> Void) {
        if Thread.current.threadDictionary[refreshApplicationCallbackKey] as? Bool == true {
            callback(UnauthorisedResponse(status: .SESSION_EXPIRED))
            return
        }

        refreshStateQueue.async {
            let sessionSnapshot = SessionStateCoordinator.requestSnapshot { () -> (state: LocalSessionState, request: URLRequest?, refreshToken: String?) in
                let state = Utils.getLocalSessionState()
                guard state.status == .EXISTS else { return (state, nil, nil) }

                let refreshUrl = URL(string: SuperTokens.refreshTokenUrl)!
                var request = URLRequest(url: refreshUrl)
                request.httpMethod = "POST"

                let antiCSRF = AntiCSRF.getToken(associatedAccessTokenUpdate: state.lastAccessTokenUpdate!)
                if antiCSRF != nil {
                    request.addValue(antiCSRF!, forHTTPHeaderField: SuperTokensConstants.antiCSRFHeaderKey)
                }

                request.addValue(SuperTokens.rid, forHTTPHeaderField: "rid")
                request.addValue(Version.supported_fdi.joined(separator: ","), forHTTPHeaderField: "fdi-version")
                request.setValue(SuperTokens.config!.tokenTransferMethod.rawValue, forHTTPHeaderField: "st-auth-mode")

                let mutableRequest = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
                Utils.setAuthorizationHeaderIfRequired(mutableRequest: mutableRequest, addRefreshToken: true)
                return (state, mutableRequest.copy() as? URLRequest, Utils.getTokenForHeaderAuth(tokenType: .refresh))
            }
            let postLockLocalSessionState = sessionSnapshot.value.state
            let refreshGeneration = sessionSnapshot.generation
            let refreshSequence = sessionSnapshot.sequence

            if refreshGeneration != expectedGeneration {
                DispatchQueue.global().async {
                    callback(responseForCurrentSession())
                }
                return
            }

            // Also covers items that can be read but not yet migrated: the refreshed tokens couldn't be saved.
            if sessionSnapshot.isStorageUnavailable {
                DispatchQueue.global().async {
                    callback(UnauthorisedResponse(status: .API_ERROR, error: SDKStorage.unavailableError))
                }
                return
            }

            if postLockLocalSessionState.status == .NOT_EXISTS {
                DispatchQueue.global().async {
                    SessionStateCoordinator.emitLifecycle(.UNAUTHORISED, expectedGeneration: refreshGeneration)
                    callback(UnauthorisedResponse(status: .SESSION_EXPIRED))
                }
                return
            }

            if postLockLocalSessionState.status != preRequestLocalSessionState.status || (postLockLocalSessionState.status == .EXISTS && preRequestLocalSessionState.status == .EXISTS && postLockLocalSessionState.lastAccessTokenUpdate! != preRequestLocalSessionState.lastAccessTokenUpdate!) {
                DispatchQueue.global().async {
                    callback(UnauthorisedResponse(status: .RETRY))
                }
                return
            }

            if refreshInProgress && activeRefreshGeneration != expectedGeneration {
                let staleCallbacks = refreshCallbacks
                refreshCallbacks.removeAll()
                refreshInProgress = false
                activeRefreshGeneration = nil
                refreshEpoch &+= 1
                DispatchQueue.global().async {
                    staleCallbacks.forEach { $0(UnauthorisedResponse(status: .SESSION_EXPIRED)) }
                }
            }

            refreshCallbacks.append(callback)
            guard !refreshInProgress else { return }
            refreshInProgress = true
            activeRefreshGeneration = expectedGeneration
            let currentRefreshEpoch = refreshEpoch

            let initialRefreshRequest = sessionSnapshot.value.request!
            let requestExecutor = networkRequestExecutor
            DispatchQueue.global().async {
                let refreshRequest = runRefreshApplicationCallback {
                    SuperTokens.config!.preAPIHook(.REFRESH_SESSION, initialRefreshRequest)
                }
                let isHeaderRefresh = Utils.carriesRefreshToken(sessionSnapshot.value.refreshToken, request: refreshRequest)

                requestExecutor(refreshRequest, { _, response, error in
                    guard let httpResponse = response as? HTTPURLResponse else {
                        completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .API_ERROR, error: error))
                        return
                    }

                    let isUnauthorised = httpResponse.statusCode == SuperTokens.config!.sessionExpiredStatusCode
                    let isIncomplete = isHeaderRefresh && Utils.isIncompleteRefresh(httpResponse: httpResponse)
                    let saveTokens = { (keepsAccessToken: Bool) -> SessionTokenUpdateResult in
                        let result = Utils.saveTokenFromHeadersWithoutFiringEvent(httpResponse: httpResponse, isRefreshResponse: true, keepsAccessToken: keepsAccessToken, isIncompleteRefresh: isIncomplete)
                        guard result.success else { return result }

                        if isUnauthorised && httpResponse.value(forHTTPHeaderField: SuperTokensConstants.frontTokenHeaderKey) == nil {
                            return SessionTokenUpdateResult(success: FrontToken.removeToken(), shouldFirePayloadUpdated: result.shouldFirePayloadUpdated, didMutateSession: true, clearsSession: true)
                        }

                        return result
                    }
                    let tokenUpdate = runRefreshApplicationCallback { SessionStateCoordinator.applyResponse(
                        expectedGeneration: refreshGeneration,
                        requestSequence: refreshSequence,
                        allowOutOfOrder: { !isIncomplete && Utils.responseStartsNewSession(httpResponse: httpResponse, isRefreshResponse: true) },
                        applyOvertakenRefresh: { saveTokens(true) }
                    ) {
                        saveTokens(false)
                    } }

                    switch tokenUpdate {
                    case .staleGeneration:
                        completeRefresh(expectedEpoch: currentRefreshEpoch, responseForCurrentSession())
                        return
                    case .outOfOrder:
                        completeRefresh(expectedEpoch: currentRefreshEpoch, responseForCurrentSession())
                        return
                    case .failed:
                        completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .API_ERROR, error: SuperTokensError.generalError(message: "Could not update session storage")))
                        return
                    case .storageUnavailable:
                        completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .API_ERROR, error: SDKStorage.unavailableError))
                        return
                    case .applied(let shouldFirePayloadUpdated, let committedGeneration):
                        if isIncomplete && httpResponse.statusCode < 300 {
                            completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .API_ERROR, error: SuperTokensError.apiError(message: "Refresh API response did not include all session tokens")))
                            return
                        }

                        if shouldFirePayloadUpdated {
                            runRefreshApplicationCallback {
                                SessionStateCoordinator.emitLifecycle(.ACCESS_TOKEN_PAYLOAD_UPDATED, expectedGeneration: committedGeneration)
                            }
                        }

                        guard SessionStateCoordinator.isCurrent(committedGeneration) else {
                            completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .SESSION_EXPIRED))
                            return
                        }

                        // Only a 401 ends the session without an explicit "remove".
                        let frontTokenInHeaders = httpResponse.value(forHTTPHeaderField: SuperTokensConstants.frontTokenHeaderKey) ?? (isUnauthorised ? "remove" : nil)
                        runRefreshApplicationCallback {
                            Utils.fireSessionUpdateEventsIfNecessary(
                                wasLoggedIn: preRequestLocalSessionState.status == .EXISTS,
                                status: httpResponse.statusCode,
                                frontTokenheaderFromResponse: frontTokenInHeaders,
                                generation: committedGeneration
                            )
                        }

                        guard SessionStateCoordinator.isCurrent(committedGeneration) else {
                            completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .SESSION_EXPIRED))
                            return
                        }

                        if httpResponse.statusCode >= 300 {
                            completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .API_ERROR, error: SuperTokensError.apiError(message: "Refresh API returned with status code: \(httpResponse.statusCode)")))
                            return
                        }

                        runRefreshApplicationCallback {
                            SuperTokens.config!.postAPIHook(.REFRESH_SESSION, refreshRequest, response)
                        }

                        guard SessionStateCoordinator.isCurrent(committedGeneration) else {
                            completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .SESSION_EXPIRED))
                            return
                        }

                        let current = responseForCurrentSession()
                        guard current.status == .RETRY else {
                            completeRefresh(expectedEpoch: currentRefreshEpoch, current)
                            return
                        }

                        runRefreshApplicationCallback {
                            SessionStateCoordinator.emitLifecycle(.REFRESH_SESSION, expectedGeneration: committedGeneration)
                        }
                        if SessionStateCoordinator.isCurrent(committedGeneration) {
                            completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .RETRY))
                        } else {
                            completeRefresh(expectedEpoch: currentRefreshEpoch, UnauthorisedResponse(status: .SESSION_EXPIRED))
                        }
                    }
                })
            }
        }
    }
    
    public override func stopLoading() {
        // Do nothing, this is required to be implemented
    }
}
