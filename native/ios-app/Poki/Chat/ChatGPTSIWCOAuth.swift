import CryptoKit
import Foundation
import Network
import os
import PiSwiftAI
import Security

/// Pure Swift OpenAI Sign in with ChatGPT (SIWC) OAuth flow for open-source apps
/// (`dynamic_agent_client` / `chatgpt.tokens.use.direct`).
///
/// First sign-in registers Poki with `client_id=dynamic_agent_client`, `agent_name_hint=Poki`,
/// and a persisted `ext_agent_host_id` (`urn:uuid:<uuid>`). Subsequent sign-ins reuse the
/// Keychain-persisted `oaiapp_*` `client_id` and omit `agent_name_hint` so OpenAI does not create
/// duplicate connected app entries (#1065). If OpenAI replies with `invalid_client` (for example
/// after the owner revoked Poki on the web), the stale `client_id` is cleared and sign-in
/// automatically falls back once to fresh `dynamic_agent_client` registration.
enum ChatGPTSIWCOAuth {
    static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let resource = "https://api.openai.com/v1"
    static let scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static let directScope = "chatgpt.tokens.use.direct"
    static let dynamicClientID = "dynamic_agent_client"
    static let agentNameHint = "Poki"
    static let defaultCallbackPort: UInt16 = 1455
    static let callbackHost = "127.0.0.1"
    static let callbackPath = "/auth/callback"
    static let callbackSuccessLocation = "\(ChatGPTBrowserSession.callbackScheme)://signed-in"
    static let callbackErrorLocation = "\(ChatGPTBrowserSession.callbackScheme)://signed-in?error=1"

    static let hostIDAccount = "chatgpt.siwc.host-id"
    static let clientIDAccount = "chatgpt.siwc.client-id"

    private static let formAllowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    struct AuthorizationRequest: Equatable, Sendable {
        let url: URL
        let state: String
        let nonce: String
        let codeVerifier: String
        let codeChallenge: String
        let redirectURI: String
        let hostID: String
        let requestedClientID: String

        var isDynamicRegistration: Bool {
            requestedClientID == ChatGPTSIWCOAuth.dynamicClientID
        }
    }

    struct AuthorizationCallback: Equatable, Sendable {
        let code: String
        let clientID: String
    }

    enum Failure: LocalizedError, Equatable, Sendable {
        case invalidClient(String?)
        case authorizationFailed(error: String, description: String?)
        case missingCode
        case stateMismatch
        case missingClientID
        case tokenExchangeFailed(status: Int, error: String?)
        case invalidTokenResponse(String)
        case listenerFailed(String)
        case timedOut
        case browserUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidClient:
                return "OpenAI rejected the saved ChatGPT app registration."
            case .authorizationFailed(let error, let description):
                return description.flatMap { $0.isEmpty ? nil : $0 } ?? "ChatGPT authorization failed: \(error)"
            case .missingCode:
                return "ChatGPT authorization callback did not include an authorization code."
            case .stateMismatch:
                return "ChatGPT authorization callback state did not match."
            case .missingClientID:
                return "ChatGPT authorization callback did not include an issued client ID."
            case .tokenExchangeFailed(let status, let error):
                if let error, !error.isEmpty {
                    return "OpenAI token exchange failed (HTTP \(status): \(error))."
                }
                return "OpenAI token exchange failed (HTTP \(status))."
            case .invalidTokenResponse(let reason):
                return "OpenAI token response was invalid: \(reason)"
            case .listenerFailed(let reason):
                return "Could not start the local ChatGPT callback listener: \(reason)"
            case .timedOut:
                return "ChatGPT sign-in timed out."
            case .browserUnavailable:
                return "Could not open the ChatGPT sign-in sheet."
            }
        }
    }

    // MARK: - Keychain persistence

    /// Persisted `ext_agent_host_id` (`urn:uuid:<lowercase-uuid>`) in Keychain, created once per
    /// Keychain service and reused across sign-ins and reconnects.
    static func hostID(service: String = ModelKeys.defaultService) throws -> String {
        if let data = try Keychain.read(hostIDAccount, service: service),
           let raw = String(data: data, encoding: .utf8),
           let normalized = normalizedUUID(from: raw) {
            return "urn:uuid:\(normalized)"
        }
        let fresh = UUID().uuidString.lowercased()
        try Keychain.write(Data(fresh.utf8), account: hostIDAccount, service: service)
        return "urn:uuid:\(fresh)"
    }

    /// Reads the persisted `oaiapp_*` client ID from Keychain. Falls back to an existing SIWC
    /// credential's `oaiapp_*` `clientId` when upgrading from an earlier sign-in.
    static func storedClientID(service: String = ModelKeys.defaultService) -> String? {
        if let data = try? Keychain.read(clientIDAccount, service: service),
           let raw = String(data: data, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != dynamicClientID {
                return trimmed
            }
        }
        if let legacy = ModelKeys.key(.chatgpt, service: service)
            .flatMap(ChatGPTAccount.decode)?
            .clientId?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           legacy.hasPrefix("oaiapp_") {
            return legacy
        }
        return nil
    }

    static func saveClientID(_ clientID: String, service: String = ModelKeys.defaultService) throws {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != dynamicClientID else { return }
        try Keychain.write(Data(trimmed.utf8), account: clientIDAccount, service: service)
    }

    static func clearClientID(service: String = ModelKeys.defaultService) throws {
        try Keychain.remove(clientIDAccount, service: service)
    }

    private static func normalizedUUID(from raw: String) -> String? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.lowercased().hasPrefix("urn:uuid:") {
            candidate = String(candidate.dropFirst("urn:uuid:".count))
        }
        guard let uuid = UUID(uuidString: candidate) else { return nil }
        return uuid.uuidString.lowercased()
    }

    // MARK: - PKCE & Authorization URL

    static func randomToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return Data(bytes).base64URL
    }

    static func codeChallenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
    }

    static func makeAuthorizationRequest(
        redirectURI: String = "http://\(callbackHost):\(defaultCallbackPort)\(callbackPath)",
        hostID: String,
        persistedClientID: String?,
        state: String = randomToken(),
        nonce: String = randomToken(),
        codeVerifier: String = randomToken()
    ) throws -> AuthorizationRequest {
        let trimmedClientID = persistedClientID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reusedClientID = trimmedClientID.flatMap { !$0.isEmpty && $0 != dynamicClientID ? $0 : nil }
        let requestedClientID = reusedClientID ?? dynamicClientID
        let challenge = codeChallenge(for: codeVerifier)

        guard var components = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false) else {
            throw Failure.listenerFailed("Invalid authorization URL.")
        }

        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "client_id", value: requestedClientID),
        ]
        // Include agent_name_hint only on first-time dynamic registration; omit when reusing an
        // issued oaiapp_* client_id so OpenAI reuses the existing app grant (#1065).
        if reusedClientID == nil {
            queryItems.append(URLQueryItem(name: "agent_name_hint", value: agentNameHint))
        }
        queryItems.append(contentsOf: [
            URLQueryItem(name: "ext_agent_host_id", value: hostID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "resource", value: resource),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "nonce", value: nonce),
        ])
        components.queryItems = queryItems

        guard let url = components.url else {
            throw Failure.listenerFailed("Could not assemble authorization URL.")
        }
        return AuthorizationRequest(
            url: url,
            state: state,
            nonce: nonce,
            codeVerifier: codeVerifier,
            codeChallenge: challenge,
            redirectURI: redirectURI,
            hostID: hostID,
            requestedClientID: requestedClientID
        )
    }

    // MARK: - Callback parsing

    static func parseCallback(
        _ components: URLComponents,
        expectedState: String,
        requestedClientID: String
    ) throws -> AuthorizationCallback {
        func value(_ name: String) -> String? {
            components.queryItems?.first(where: { $0.name == name })?.value
        }

        let returnedState = value("state")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let returnedState, !returnedState.isEmpty, returnedState != expectedState {
            throw Failure.stateMismatch
        }

        if let error = value("error")?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            let description = value("error_description")?.trimmingCharacters(in: .whitespacesAndNewlines)
            if error.caseInsensitiveCompare("invalid_client") == .orderedSame {
                throw Failure.invalidClient(description)
            }
            if returnedState != expectedState {
                throw Failure.stateMismatch
            }
            throw Failure.authorizationFailed(error: error, description: description)
        }

        guard returnedState == expectedState else {
            throw Failure.stateMismatch
        }
        guard let code = value("code")?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else {
            throw Failure.missingCode
        }

        let callbackClientID = value("client_id")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedClientID: String
        if let callbackClientID, !callbackClientID.isEmpty, callbackClientID != dynamicClientID {
            resolvedClientID = callbackClientID
        } else if !requestedClientID.isEmpty, requestedClientID != dynamicClientID {
            resolvedClientID = requestedClientID
        } else {
            throw Failure.missingClientID
        }

        return AuthorizationCallback(code: code, clientID: resolvedClientID)
    }

    // MARK: - Token exchange

    static func formURLEncoded(_ fields: [(String, String)]) -> Data {
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: formAllowedCharacters) ?? value
        }
        let body = fields.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
        return Data(body.utf8)
    }

    static func isInvalidClientErrorText(_ text: String) -> Bool {
        text.range(of: "invalid_client", options: .caseInsensitive) != nil
    }

    static func exchangeCode(
        _ callback: AuthorizationCallback,
        verifier: String,
        redirectURI: String,
        tokenURL: URL = tokenURL,
        session: URLSession = .shared,
        now: Date = Date()
    ) async throws -> OAuthCredentials {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        request.httpBody = formURLEncoded([
            ("grant_type", "authorization_code"),
            ("client_id", callback.clientID),
            ("code", callback.code),
            ("code_verifier", verifier),
            ("redirect_uri", redirectURI),
            ("resource", resource),
        ])

        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard (200..<300).contains(status) else {
            let errorObject = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let errorCode = (errorObject?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let errorDescription = (errorObject?["error_description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if errorCode?.caseInsensitiveCompare("invalid_client") == .orderedSame
                || (errorCode == nil && isInvalidClientErrorText(String(decoding: data, as: UTF8.self))) {
                throw Failure.invalidClient(errorDescription)
            }
            throw Failure.tokenExchangeFailed(status: status, error: errorCode)
        }

        return try decodeTokenResponse(data, clientID: callback.clientID, now: now)
    }

    static func decodeTokenResponse(
        _ data: Data,
        clientID: String,
        now: Date = Date()
    ) throws -> OAuthCredentials {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure.invalidTokenResponse("response body must be a JSON object")
        }

        func requiredString(_ field: String) throws -> String {
            guard let raw = json[field] as? String else {
                throw Failure.invalidTokenResponse("missing \(field)")
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw Failure.invalidTokenResponse("empty \(field)")
            }
            return trimmed
        }

        let access = try requiredString("access_token")
        let refresh = try requiredString("refresh_token")
        _ = try requiredString("id_token")
        let scopeString = try requiredString("scope")

        guard !(json["expires_in"] is Bool),
              let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue,
              expiresIn.isFinite, expiresIn > 0 else {
            throw Failure.invalidTokenResponse("invalid expires_in")
        }

        let scopes = scopeString.split(whereSeparator: \.isWhitespace).map(String.init)
        guard scopes.contains(directScope) else {
            throw Failure.invalidTokenResponse("grant did not include \(directScope)")
        }

        let expires = now.timeIntervalSince1970 * 1000 + expiresIn * 1000 - 180_000
        return OAuthCredentials(
            refresh: refresh,
            access: access,
            expires: expires,
            clientId: clientID,
            scopes: scopes
        )
    }

    // MARK: - End-to-end sign-in with invalid_client fallback

    /// Runs the full pure-Swift SIWC browser OAuth flow, persisting the issued `client_id` and
    /// `OAuthCredentials` to Keychain. When a previously persisted `oaiapp_*` `client_id` is
    /// rejected with `invalid_client` during authorization or token exchange, clears the stale
    /// `client_id` and retries once with `dynamic_agent_client` + `agent_name_hint=Poki`.
    static func signIn(
        service: String = ModelKeys.defaultService,
        callbackPort: UInt16 = defaultCallbackPort,
        tokenURL: URL = tokenURL,
        session: URLSession = .shared,
        timeout: Duration = .seconds(900),
        openBrowser: @escaping @MainActor (URL, @escaping @MainActor (ChatGPTBrowserSession.Outcome) -> Void) throws -> Void,
        closeBrowser: @escaping @MainActor () -> Void = {}
    ) async throws -> OAuthCredentials {
        let hostID = try hostID(service: service)
        var persistedClientID = storedClientID(service: service)

        while true {
            try Task.checkCancellation()
            do {
                let credentials = try await performAttempt(
                    hostID: hostID,
                    persistedClientID: persistedClientID,
                    callbackPort: callbackPort,
                    tokenURL: tokenURL,
                    session: session,
                    timeout: timeout,
                    openBrowser: openBrowser,
                    closeBrowser: closeBrowser
                )
                if let issuedClientID = credentials.clientId {
                    try saveClientID(issuedClientID, service: service)
                }
                try ChatGPTAccount.save(credentials, service: service)
                return credentials
            } catch Failure.invalidClient(let description) {
                await closeBrowser()
                guard persistedClientID != nil else {
                    throw Failure.invalidClient(description)
                }
                try? clearClientID(service: service)
                persistedClientID = nil
            }
        }
    }

    private static func performAttempt(
        hostID: String,
        persistedClientID: String?,
        callbackPort: UInt16,
        tokenURL: URL,
        session: URLSession,
        timeout: Duration,
        openBrowser: @escaping @MainActor (URL, @escaping @MainActor (ChatGPTBrowserSession.Outcome) -> Void) throws -> Void,
        closeBrowser: @escaping @MainActor () -> Void
    ) async throws -> OAuthCredentials {
        let state = randomToken()
        let nonce = randomToken()
        let verifier = randomToken()
        let trimmedPersisted = persistedClientID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedClientID = trimmedPersisted.flatMap { !$0.isEmpty && $0 != dynamicClientID ? $0 : nil } ?? dynamicClientID

        let server = try await LoopbackCallbackServer.start(
            port: callbackPort,
            expectedState: state,
            requestedClientID: requestedClientID,
            timeout: timeout
        )
        defer {
            Task { await server.close() }
        }

        let redirectURI = await server.redirectURI()
        let authRequest: AuthorizationRequest
        do {
            authRequest = try makeAuthorizationRequest(
                redirectURI: redirectURI,
                hostID: hostID,
                persistedClientID: persistedClientID,
                state: state,
                nonce: nonce,
                codeVerifier: verifier
            )
            try await MainActor.run {
                try openBrowser(authRequest.url) { outcome in
                    // `.returned` means our loopback listener already redirected the browser to
                    // `poki-chatgpt://signed-in` (or `?error=1`); let `server.wait()` deliver the result.
                    guard outcome != .returned else { return }
                    Task {
                        await server.abort(
                            with: outcome == .cancelled ? CancellationError() : Failure.browserUnavailable
                        )
                    }
                }
            }
        } catch {
            await server.close()
            await closeBrowser()
            throw error
        }

        let callback: AuthorizationCallback
        do {
            callback = try await server.wait()
        } catch {
            await server.close()
            await closeBrowser()
            throw error
        }

        // Release port 1455 immediately after the browser callback is received so any fallback
        // attempt can re-bind cleanly without waiting for token exchange.
        await server.close()
        await closeBrowser()

        return try await exchangeCode(
            callback,
            verifier: authRequest.codeVerifier,
            redirectURI: authRequest.redirectURI,
            tokenURL: tokenURL,
            session: session
        )
    }

    // MARK: - Loopback HTTP callback server

    /// Local HTTP listener on `127.0.0.1` for `/auth/callback`. Responds immediately with a 302
    /// redirect to `poki-chatgpt://signed-in` (or `poki-chatgpt://signed-in?error=1`) so
    /// `ASWebAuthenticationSession` closes automatically.
    actor LoopbackCallbackServer {
        private static let maxHeaderBytes = 16_384

        private let listener: NWListener
        private let queue = DispatchQueue(label: "nz.zheha.poki.siwc.callback")
        private let expectedState: String
        private let requestedClientID: String
        private var boundPort: UInt16?
        private var settled: Result<AuthorizationCallback, Error>?
        private var waiters: [UUID: CheckedContinuation<AuthorizationCallback, Error>] = [:]
        private var connections: [NWConnection] = []
        private var timeoutTask: Task<Void, Never>?
        private var closed = false

        private init(listener: NWListener, expectedState: String, requestedClientID: String) {
            self.listener = listener
            self.expectedState = expectedState
            self.requestedClientID = requestedClientID
        }

        static func start(
            port: UInt16 = ChatGPTSIWCOAuth.defaultCallbackPort,
            expectedState: String,
            requestedClientID: String,
            timeout: Duration = .seconds(900)
        ) async throws -> LoopbackCallbackServer {
            try Task.checkCancellation()
            let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(
                host: NWEndpoint.Host(ChatGPTSIWCOAuth.callbackHost),
                port: nwPort
            )
            // A fixed port is already specified in requiredLocalEndpoint; passing it again via
            // `on:` causes NWError 22 on Apple platforms.
            let listener = port == 0
                ? try NWListener(using: parameters, on: nwPort)
                : try NWListener(using: parameters)

            let server = LoopbackCallbackServer(
                listener: listener,
                expectedState: expectedState,
                requestedClientID: requestedClientID
            )
            try await server.startListener()
            await server.startTimeout(timeout)
            return server
        }

        func port() -> UInt16 {
            boundPort ?? 0
        }

        func redirectURI() -> String {
            "http://\(ChatGPTSIWCOAuth.callbackHost):\(boundPort ?? 0)\(ChatGPTSIWCOAuth.callbackPath)"
        }

        func wait() async throws -> AuthorizationCallback {
            let id = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if let settled {
                        continuation.resume(with: settled)
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        func abort(with error: Error) {
            finish(.failure(error))
        }

        func close() {
            guard !closed else { return }
            closed = true
            finish(.failure(CancellationError()))
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            for connection in connections {
                connection.cancel()
            }
            connections.removeAll()
        }

        static func redirectResponse(location: String) -> Data {
            let headers = [
                "HTTP/1.1 302 Found",
                "Location: \(location)",
                "Cache-Control: no-store",
                "Content-Length: 0",
                "Connection: close",
                "",
                "",
            ]
            return Data(headers.joined(separator: "\r\n").utf8)
        }

        static func statusResponse(code: Int, reason: String) -> Data {
            let headers = [
                "HTTP/1.1 \(code) \(reason)",
                "Cache-Control: no-store",
                "Content-Length: 0",
                "Connection: close",
                "",
                "",
            ]
            return Data(headers.joined(separator: "\r\n").utf8)
        }

        private func cancelWaiter(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }

        private func startTimeout(_ timeout: Duration) {
            timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                await self?.finish(.failure(Failure.timedOut))
            }
        }

        private func finish(_ result: Result<AuthorizationCallback, Error>) {
            guard settled == nil else { return }
            settled = result
            timeoutTask?.cancel()
            timeoutTask = nil
            for waiter in waiters.values {
                waiter.resume(with: result)
            }
            waiters.removeAll()
        }

        private func startListener() async throws {
            let listener = self.listener
            do {
                try await withTaskCancellationHandler {
                    try await waitForListenerReady()
                    try Task.checkCancellation()
                } onCancel: {
                    listener.cancel()
                }
            } catch {
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        }

        private func waitForListenerReady() async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let resumed = OSAllocatedUnfairLock(initialState: false)
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        guard let self else { return }
                        Task {
                            await self.captureBoundPort()
                            if resumed.withLock({ value in
                                guard !value else { return false }
                                value = true
                                return true
                            }) {
                                continuation.resume()
                            }
                        }
                    case .failed(let error):
                        if resumed.withLock({ value in
                            guard !value else { return false }
                            value = true
                            return true
                        }) {
                            continuation.resume(throwing: Failure.listenerFailed(error.localizedDescription))
                        } else {
                            Task { await self?.finish(.failure(Failure.listenerFailed(error.localizedDescription))) }
                        }
                    case .cancelled:
                        if resumed.withLock({ value in
                            guard !value else { return false }
                            value = true
                            return true
                        }) {
                            continuation.resume(throwing: CancellationError())
                        }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    Task { await self?.handle(connection) }
                }
                listener.start(queue: queue)
            }
        }

        private func captureBoundPort() {
            boundPort = listener.port?.rawValue
        }

        private final class ReceiveBuffer: Sendable {
            let data = OSAllocatedUnfairLock(initialState: Data())
        }

        private func handle(_ connection: NWConnection) {
            guard !closed else {
                connection.cancel()
                return
            }
            connections.append(connection)
            connection.start(queue: queue)
            receive(connection, buffer: ReceiveBuffer())
        }

        private func receive(_ connection: NWConnection, buffer: ReceiveBuffer) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, isComplete, error in
                enum ReadOutcome {
                    case line(String)
                    case overflow
                    case incomplete
                }

                let outcome: ReadOutcome = buffer.data.withLock { accumulated in
                    if let chunk {
                        accumulated.append(chunk)
                    }
                    if let range = accumulated.range(of: Data("\r\n".utf8)) {
                        let line = String(decoding: accumulated[..<range.lowerBound], as: UTF8.self)
                        return .line(line)
                    }
                    if accumulated.count > Self.maxHeaderBytes {
                        return .overflow
                    }
                    return .incomplete
                }

                switch outcome {
                case .line(let line):
                    Task { await self?.processRequestLine(line, on: connection) }
                case .overflow:
                    Task { await self?.send(Self.statusResponse(code: 400, reason: "Bad Request"), on: connection) }
                case .incomplete:
                    if isComplete || error != nil {
                        Task { await self?.drop(connection) }
                    } else {
                        Task { await self?.receive(connection, buffer: buffer) }
                    }
                }
            }
        }

        private func drop(_ connection: NWConnection) {
            connection.cancel()
            connections.removeAll { $0 === connection }
        }

        private func processRequestLine(_ line: String, on connection: NWConnection) async {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2,
                  let boundPort,
                  let components = URLComponents(string: "http://\(ChatGPTSIWCOAuth.callbackHost):\(boundPort)\(parts[1])") else {
                await send(Self.statusResponse(code: 400, reason: "Bad Request"), on: connection)
                return
            }

            guard parts[0] == "GET", components.path == ChatGPTSIWCOAuth.callbackPath else {
                await send(Self.statusResponse(code: 404, reason: "Not Found"), on: connection)
                return
            }

            if let settled {
                let location: String
                switch settled {
                case .success: location = ChatGPTSIWCOAuth.callbackSuccessLocation
                case .failure: location = ChatGPTSIWCOAuth.callbackErrorLocation
                }
                await send(Self.redirectResponse(location: location), on: connection)
                return
            }

            do {
                let callback = try ChatGPTSIWCOAuth.parseCallback(
                    components,
                    expectedState: expectedState,
                    requestedClientID: requestedClientID
                )
                await send(Self.redirectResponse(location: ChatGPTSIWCOAuth.callbackSuccessLocation), on: connection)
                finish(.success(callback))
            } catch {
                await send(Self.redirectResponse(location: ChatGPTSIWCOAuth.callbackErrorLocation), on: connection)
                finish(.failure(error))
            }
        }

        private func send(_ payload: Data, on connection: NWConnection) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let completed = OSAllocatedUnfairLock(initialState: false)
                connection.send(content: payload, completion: .contentProcessed { _ in
                    connection.cancel()
                    if completed.withLock({ done in
                        guard !done else { return false }
                        done = true
                        return true
                    }) {
                        continuation.resume()
                    }
                })
            }
            connections.removeAll { $0 === connection }
        }
    }
}
