import CryptoKit
import PiSwiftAI
import Security
import XCTest
@testable import Poki

@MainActor
final class ChatGPTSignInTests: XCTestCase {
    private static let issued = """
    {"access_token":"test-access-rotated","refresh_token":"test-refresh-rotated","id_token":"test-id",
     "scope":"chatgpt.tokens.use.direct","expires_in":3600}
    """
    private var codexService = ""
    private var modelKeysService = ""
    private var codexHome: URL!
    private var savedLanguage = AppLocalization.system

    override func setUpWithError() throws {
        try super.setUpWithError()
        codexService = "Codex Auth Test.\(UUID().uuidString)"
        modelKeysService = "Poki ModelKeys Test.\(UUID().uuidString)"
        codexHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatgpt-signin-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        savedLanguage = AppLocalization.shared.preference
        AppLocalization.shared.preference = "en"
        ModelServerStub.clear()
        ModelServerStub.additionalHosts = ["api.openai.com", "auth.openai.com", "chatgpt.com"]
        URLProtocol.registerClass(ModelServerStub.self)
    }

    override func tearDownWithError() throws {
        URLProtocol.unregisterClass(ModelServerStub.self)
        ModelServerStub.clear()
        AppLocalization.shared.preference = savedLanguage
        var firstError: Error?
        for service in [codexService, modelKeysService] where !service.isEmpty {
            do {
                try TestKeychain.deleteAll(in: service)
                let remaining = try Keychain.readAll(service: service)
                XCTAssertTrue(remaining.isEmpty, "Expected Keychain service \(service) to be clean")
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let codexHome, FileManager.default.fileExists(atPath: codexHome.path(percentEncoded: false)) {
            do {
                try FileManager.default.removeItem(at: codexHome)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        codexService = ""
        modelKeysService = ""
        codexHome = nil
        try super.tearDownWithError()
        if let firstError {
            throw firstError
        }
    }

    func testSharedCodexSignInSelectsTheTextProviderWithoutALegacyCredential() async throws {
        try await withIsolatedServices {
            try await withSharedCodexSignIn("fixture-shared-access") {
                XCTAssertTrue(ChatGPTAccount.signedIn)
                let model = try XCTUnwrap(ModelProvider.chatgpt.piModel("gpt-6.1-sol"))
                XCTAssertEqual(model.provider, "openai-codex")
                let token = await ModelCredential.apiKey(for: .chatgpt, piProvider: model.provider)
                XCTAssertEqual(token, "fixture-shared-access")
            }
        }
    }

    func testRejectedSharedCodexSignInUsesHTTPStatusToAskForSignIn() async throws {
        let expiry = Int(Date().addingTimeInterval(3600).timeIntervalSince1970)
        let jwt = try TestKeychain.makeJWT(payload: [
            "exp": expiry,
            "https://api.openai.com/auth": ["chatgpt_account_id": "fixture-account"],
        ])
        try await withIsolatedServices {
            try await withSharedCodexSignIn(jwt) {
                for status in [400, 401, 403, 429, 502, 503] {
                    ModelServerStub.answer = (status, #"{"error":{"message":"private-body Authorization: Bearer test-secret; Cookie: session=test-cookie","access_token":"test-access","refresh_token":"test-refresh"}}"#)
                    ModelServerStub.recordedReset()
                    let outcome = try await runTextRequest()
                    guard case .failed(let message) = outcome else {
                        XCTFail("Expected an HTTP \(status) failure, got \(outcome)")
                        continue
                    }
                    if status == 401 {
                        XCTAssertEqual(message, "Sign in to ChatGPT again. Open Settings, then Models.")
                    } else {
                        XCTAssertTrue(message.contains("HTTP \(status)"), message)
                    }
                    for secret in ["private-body", "test-secret", "test-cookie", "test-access", "test-refresh"] {
                        XCTAssertFalse(message.contains(secret), "The server body must stay private")
                    }
                }
            }
        }
    }

    func testRecoveredReplyAndNetworkFailureReachTheOwnerPrivately() async throws {
        let expiry = Int(Date().addingTimeInterval(3600).timeIntervalSince1970)
        let jwt = try TestKeychain.makeJWT(payload: [
            "exp": expiry,
            "https://api.openai.com/auth": ["chatgpt_account_id": "fixture-account"],
        ])
        try await withIsolatedServices {
            try await withSharedCodexSignIn(jwt) {
                let reply = FakeCompletions.responsesText("OK")
                ModelServerStub.responder = { _, _ in
                    if ModelServerStub.requests.count == 1 {
                        return (503, "application/json", "private upstream body")
                    }
                    return (200, "text/event-stream", reply)
                }
                var delivered: [String] = []
                let recovered = try await runTextRequest { delivered.append($0) }
                XCTAssertEqual(recovered, .done)
                XCTAssertEqual(delivered, ["OK"])
                XCTAssertEqual(ModelServerStub.requests.count, 2)
                ModelServerStub.responder = nil

                for code in [-1005, -1001] {
                    let event: [String: Any] = ["type": "error", "code": "transport_error",
                                               "message": "(URLError \(code)): Authorization: Bearer test-private-credential; Cookie: test-private-cookie"]
                    let json = try TestJSON.encodeString(event)
                    ModelServerStub.answer = (200, "data: \(json)\n\n")
                    ModelServerStub.recordedReset()
                    let outcome = try await runTextRequest()
                    guard case .failed(let message) = outcome else {
                        XCTFail("Expected a network failure, got \(outcome)")
                        continue
                    }
                    XCTAssertTrue(message.contains("URLError \(code)"), message)
                    XCTAssertFalse(message.contains("test-private-credential"))
                    XCTAssertFalse(message.contains("test-private-cookie"))
                    XCTAssertEqual(ModelServerStub.requests.count, 1, "An error in a received stream must not replay the request")
                }
            }
        }
    }

    private func withIsolatedServices(_ run: () async throws -> Void) async throws {
        try await ModelKeys.$defaultService.withValue(modelKeysService) {
            try await CodexAccount.$defaultService.withValue(codexService) {
                try await CodexAccount.$defaultHome.withValue(codexHome) {
                    try await run()
                }
            }
        }
    }

    private func withSharedCodexSignIn(_ access: String, run: () async throws -> Void) async throws {
        try ChatGPTAccount.signOut(service: modelKeysService)
        let home = try XCTUnwrap(codexHome)
        let account = try IsolatedTestStorage.codexAccountKey(for: home)
        let stored = try TestKeychain.makeCodexCredentialData(
            accessToken: access,
            refreshToken: "fixture-shared-refresh"
        )
        TestKeychain.addRaw(service: codexService, account: account, data: stored)

        var runError: Error?
        do {
            try await run()
        } catch {
            runError = error
        }
        try Keychain.remove(account, service: codexService)
        if let runError {
            throw runError
        }
    }

    func testExpiredSignInSharesRenewalAndStoresTheRotatedCredential() async throws {
        try await withIsolatedServices {
            try saveCredential(expiresIn: -60, refresh: "test-refresh-old")
            ModelServerStub.answer = (200, Self.issued)
            async let title = ModelCredential.apiKey(for: .chatgpt)
            async let reply = ModelCredential.apiKey(for: .chatgpt)
            let access = await [title, reply]
            XCTAssertEqual(access, ["test-access-rotated", "test-access-rotated"])
            XCTAssertEqual(ModelServerStub.requests.compactMap(\.url?.path), ["/api/accounts/oauth/token"])
            let persisted = ModelKeys.key(.chatgpt, service: modelKeysService).flatMap(ChatGPTAccount.decode)
            XCTAssertEqual(persisted?.refresh, "test-refresh-rotated")
        }
    }

    func testExpiredSignInWithoutRefreshAsksToSignInWithoutSendingToTheModel() async throws {
        try await withIsolatedServices {
            try saveCredential(expiresIn: -60, refresh: "")
            ModelServerStub.answer = (418, "The model should not receive an expired credential.")
            let outcome = try await runTextRequest()
            XCTAssertEqual(outcome, .failed("Sign in to ChatGPT again. Open Settings, then Models."))
            XCTAssertTrue(ModelServerStub.requests.isEmpty)
        }
    }

    func testRejectedSignInAsksToSignInAndKeepsTheServerBodyPrivate() async throws {
        try await withIsolatedServices {
            try saveCredential(expiresIn: 600, refresh: "test-refresh-old")
            ModelServerStub.answer = (401, #"{"error":{"message":"test-private-server-body"}}"#)
            let outcome = try await runTextRequest()
            XCTAssertEqual(outcome, .failed("Sign in to ChatGPT again. Open Settings, then Models."))
            XCTAssertEqual(ModelServerStub.requests.last?.url?.path, "/v1/responses")
        }
    }

    func testSIWCFirstRegistrationAuthorizationURLUsesDynamicClientAndPersistedHostID() throws {
        let hostID = try ChatGPTSIWCOAuth.hostID(service: modelKeysService)
        XCTAssertTrue(hostID.hasPrefix("urn:uuid:"))
        let secondHostID = try ChatGPTSIWCOAuth.hostID(service: modelKeysService)
        XCTAssertEqual(secondHostID, hostID, "ext_agent_host_id must stay stable in Keychain")

        let verifier = "fixture-pkce-verifier-value"
        let request = try ChatGPTSIWCOAuth.makeAuthorizationRequest(
            redirectURI: "http://127.0.0.1:1455/auth/callback",
            hostID: hostID,
            persistedClientID: nil,
            state: "fixture-state",
            nonce: "fixture-nonce",
            codeVerifier: verifier
        )

        XCTAssertTrue(request.isDynamicRegistration)
        let components = try XCTUnwrap(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "auth.openai.com")
        XCTAssertEqual(components.path, "/api/accounts/authorize")

        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["client_id"], "dynamic_agent_client")
        XCTAssertEqual(query["agent_name_hint"], "Poki")
        XCTAssertEqual(query["ext_agent_host_id"], hostID)
        XCTAssertEqual(query["response_type"], "code")
        XCTAssertEqual(query["redirect_uri"], "http://127.0.0.1:1455/auth/callback")
        XCTAssertEqual(query["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(query["scope"], "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct")
        XCTAssertEqual(query["state"], "fixture-state")
        XCTAssertEqual(query["nonce"], "fixture-nonce")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        let expectedChallenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        XCTAssertEqual(query["code_challenge"], expectedChallenge)
    }

    func testSIWCReconnectReusesPersistedClientIDAndOmitsAgentNameHint() throws {
        let hostID = try ChatGPTSIWCOAuth.hostID(service: modelKeysService)
        try ChatGPTSIWCOAuth.saveClientID("oaiapp_existing_123", service: modelKeysService)
        XCTAssertEqual(ChatGPTSIWCOAuth.storedClientID(service: modelKeysService), "oaiapp_existing_123")

        let request = try ChatGPTSIWCOAuth.makeAuthorizationRequest(
            redirectURI: "http://127.0.0.1:1455/auth/callback",
            hostID: hostID,
            persistedClientID: ChatGPTSIWCOAuth.storedClientID(service: modelKeysService),
            state: "reconnect-state",
            nonce: "reconnect-nonce",
            codeVerifier: "reconnect-verifier"
        )

        XCTAssertFalse(request.isDynamicRegistration)
        let components = try XCTUnwrap(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["client_id"], "oaiapp_existing_123")
        XCTAssertNil(query["agent_name_hint"], "Reconnect with persisted oaiapp_* client_id must omit agent_name_hint")
        XCTAssertEqual(query["ext_agent_host_id"], hostID)

        // Callback without client_id echoed must still resolve to the reused client_id.
        let callbackURL = try XCTUnwrap(URLComponents(string: "http://127.0.0.1:1455/auth/callback?code=code-1&state=reconnect-state"))
        let callback = try ChatGPTSIWCOAuth.parseCallback(
            callbackURL,
            expectedState: "reconnect-state",
            requestedClientID: request.requestedClientID
        )
        XCTAssertEqual(callback, ChatGPTSIWCOAuth.AuthorizationCallback(code: "code-1", clientID: "oaiapp_existing_123"))
    }

    func testSIWCLoopbackServerRedirectsSuccessAndErrorToCustomScheme() async throws {
        let noRedirect = NoRedirectDelegate()
        let clientSession = URLSession(configuration: .ephemeral, delegate: noRedirect, delegateQueue: nil)
        defer { clientSession.finishTasksAndInvalidate() }

        // 1. Success callback: 404 on unrelated path, then 302 to poki-chatgpt://signed-in.
        let server = try await ChatGPTSIWCOAuth.LoopbackCallbackServer.start(
            port: 0,
            expectedState: "state-ok",
            requestedClientID: ChatGPTSIWCOAuth.dynamicClientID,
            timeout: .seconds(10)
        )
        let port = await server.port()
        XCTAssertGreaterThan(port, 0)

        let faviconURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/favicon.ico"))
        let (_, faviconResponse) = try await clientSession.data(from: faviconURL)
        XCTAssertEqual((faviconResponse as? HTTPURLResponse)?.statusCode, 404)

        let waitTask = Task { try await server.wait() }
        let okURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/auth/callback?code=auth-code-1&state=state-ok&client_id=oaiapp_issued_1"))
        let (_, okResponse) = try await clientSession.data(from: okURL)
        let okHTTP = try XCTUnwrap(okResponse as? HTTPURLResponse)
        XCTAssertEqual(okHTTP.statusCode, 302)
        XCTAssertEqual(okHTTP.value(forHTTPHeaderField: "Location"), "poki-chatgpt://signed-in")

        let callback = try await waitTask.value
        XCTAssertEqual(callback, ChatGPTSIWCOAuth.AuthorizationCallback(code: "auth-code-1", clientID: "oaiapp_issued_1"))
        await server.close()

        // 2. Failure callback (invalid_client): 302 to poki-chatgpt://signed-in?error=1 and throws .invalidClient.
        let errServer = try await ChatGPTSIWCOAuth.LoopbackCallbackServer.start(
            port: 0,
            expectedState: "state-err",
            requestedClientID: "oaiapp_revoked",
            timeout: .seconds(10)
        )
        let errPort = await errServer.port()
        let errWaitTask = Task { try await errServer.wait() }
        let errURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(errPort)/auth/callback?error=invalid_client&state=state-err"))
        let (_, errResponse) = try await clientSession.data(from: errURL)
        let errHTTP = try XCTUnwrap(errResponse as? HTTPURLResponse)
        XCTAssertEqual(errHTTP.statusCode, 302)
        XCTAssertEqual(errHTTP.value(forHTTPHeaderField: "Location"), "poki-chatgpt://signed-in?error=1")

        do {
            _ = try await errWaitTask.value
            XCTFail("Expected invalid_client failure")
        } catch let failure as ChatGPTSIWCOAuth.Failure {
            XCTAssertEqual(failure, .invalidClient(nil))
        }
        await errServer.close()
    }

    func testSIWCInvalidClientOnAuthorizationCallbackClearsOldClientIDAndFallsBackToDynamicRegistration() async throws {
        try await withIsolatedServices {
            try ChatGPTSIWCOAuth.saveClientID("oaiapp_revoked_1", service: modelKeysService)
            let initialHostID = try ChatGPTSIWCOAuth.hostID(service: modelKeysService)

            ModelServerStub.answer = (200, Self.issued)
            let noRedirect = NoRedirectDelegate()
            let callbackSession = URLSession(configuration: .ephemeral, delegate: noRedirect, delegateQueue: nil)
            defer { callbackSession.finishTasksAndInvalidate() }

            var openedURLs: [URL] = []
            let credentials = try await ChatGPTSIWCOAuth.signIn(
                service: modelKeysService,
                callbackPort: 0,
                timeout: .seconds(10),
                openBrowser: { url, onClose in
                    openedURLs.append(url)
                    let attempt = openedURLs.count
                    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                    let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
                    let redirectURI = query["redirect_uri"] ?? ""
                    let state = query["state"] ?? ""
                    Task {
                        let callbackString: String
                        if attempt == 1 {
                            callbackString = "\(redirectURI)?error=invalid_client&state=\(state)"
                        } else {
                            callbackString = "\(redirectURI)?code=fresh-code&state=\(state)&client_id=oaiapp_reissued_2"
                        }
                        if let callbackURL = URL(string: callbackString) {
                            _ = try? await callbackSession.data(from: callbackURL)
                        }
                        await MainActor.run { onClose(.returned) }
                    }
                }
            )

            XCTAssertEqual(openedURLs.count, 2, "Must retry once with dynamic_agent_client after invalid_client")
            let firstQuery = Dictionary(uniqueKeysWithValues: (URLComponents(url: openedURLs[0], resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(firstQuery["client_id"], "oaiapp_revoked_1")
            XCTAssertNil(firstQuery["agent_name_hint"])
            XCTAssertEqual(firstQuery["ext_agent_host_id"], initialHostID)

            let secondQuery = Dictionary(uniqueKeysWithValues: (URLComponents(url: openedURLs[1], resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(secondQuery["client_id"], "dynamic_agent_client")
            XCTAssertEqual(secondQuery["agent_name_hint"], "Poki")
            XCTAssertEqual(secondQuery["ext_agent_host_id"], initialHostID)

            XCTAssertEqual(credentials.clientId, "oaiapp_reissued_2")
            XCTAssertEqual(credentials.access, "test-access-rotated")
            XCTAssertEqual(ChatGPTSIWCOAuth.storedClientID(service: modelKeysService), "oaiapp_reissued_2")
            XCTAssertTrue(ChatGPTAccount.hasSIWCCredential(service: modelKeysService))
        }
    }

    func testSIWCInvalidClientOnTokenExchangeClearsOldClientIDAndFallsBackToDynamicRegistration() async throws {
        try await withIsolatedServices {
            try ChatGPTSIWCOAuth.saveClientID("oaiapp_revoked_token", service: modelKeysService)

            ModelServerStub.responder = { _, _ in
                if ModelServerStub.requests.count == 1 {
                    return (400, "application/json", #"{"error":"invalid_client","error_description":"revoked"}"#)
                }
                return (200, "application/json", Self.issued)
            }
            let noRedirect = NoRedirectDelegate()
            let callbackSession = URLSession(configuration: .ephemeral, delegate: noRedirect, delegateQueue: nil)
            defer { callbackSession.finishTasksAndInvalidate() }

            var openedURLs: [URL] = []
            let credentials = try await ChatGPTSIWCOAuth.signIn(
                service: modelKeysService,
                callbackPort: 0,
                timeout: .seconds(10),
                openBrowser: { url, onClose in
                    openedURLs.append(url)
                    let attempt = openedURLs.count
                    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                    let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
                    let redirectURI = query["redirect_uri"] ?? ""
                    let state = query["state"] ?? ""
                    Task {
                        let callbackString = attempt == 1
                            ? "\(redirectURI)?code=stale-code&state=\(state)"
                            : "\(redirectURI)?code=new-code&state=\(state)&client_id=oaiapp_fresh_3"
                        if let callbackURL = URL(string: callbackString) {
                            _ = try? await callbackSession.data(from: callbackURL)
                        }
                        await MainActor.run { onClose(.returned) }
                    }
                }
            )

            XCTAssertEqual(openedURLs.count, 2)
            XCTAssertEqual(ModelServerStub.requests.count, 2)
            XCTAssertEqual(credentials.clientId, "oaiapp_fresh_3")
            XCTAssertEqual(ChatGPTSIWCOAuth.storedClientID(service: modelKeysService), "oaiapp_fresh_3")
        }
    }

    func testDualTrackPriorityPrefersSIWCOverCodexAndSignOutPreservesPersistedClientID() async throws {
        try await withIsolatedServices {
            try ChatGPTSIWCOAuth.saveClientID("oaiapp_keep_me", service: modelKeysService)
            let hostID = try ChatGPTSIWCOAuth.hostID(service: modelKeysService)
            try saveCredential(expiresIn: 600, refresh: "siwc-refresh")

            // Seed Codex alongside SIWC: text must still choose SIWC (`openai`), never `openai-codex`.
            let home = try XCTUnwrap(codexHome)
            let codexAccountKey = try IsolatedTestStorage.codexAccountKey(for: home)
            let codexData = try TestKeychain.makeCodexCredentialData(
                accessToken: "fixture-codex-access",
                refreshToken: "fixture-codex-refresh"
            )
            TestKeychain.addRaw(service: codexService, account: codexAccountKey, data: codexData)

            let dualModel = try XCTUnwrap(ModelProvider.chatgpt.piModel("gpt-6.1-sol"))
            XCTAssertEqual(dualModel.provider, "openai")
            let dualToken = await ModelCredential.apiKey(for: .chatgpt, piProvider: dualModel.provider)
            XCTAssertEqual(dualToken, "test-access-old")

            // Signing out SIWC drops SIWC tokens while keeping host_id and client_id for reconnect,
            // and text falls back to Codex while Codex remains present.
            try ChatGPTAccount.signOut(service: modelKeysService)
            XCTAssertFalse(ChatGPTAccount.hasSIWCCredential(service: modelKeysService))
            XCTAssertEqual(try ChatGPTSIWCOAuth.hostID(service: modelKeysService), hostID)
            XCTAssertEqual(ChatGPTSIWCOAuth.storedClientID(service: modelKeysService), "oaiapp_keep_me")

            let fallbackModel = try XCTUnwrap(ModelProvider.chatgpt.piModel("gpt-6.1-sol"))
            XCTAssertEqual(fallbackModel.provider, "openai-codex")
            let fallbackToken = await ModelCredential.apiKey(for: .chatgpt, piProvider: fallbackModel.provider)
            XCTAssertEqual(fallbackToken, "fixture-codex-access")

            try Keychain.remove(codexAccountKey, service: codexService)

            // SIWC-only signOutIncludingVoice must succeed without touching Codex runtime.
            try saveCredential(expiresIn: 600, refresh: "siwc-refresh-2")
            try await ChatGPTAccount.signOutIncludingVoice(
                voice: CodexVoice(codexService: codexService, home: home),
                codexService: codexService,
                codexHome: home,
                modelKeysService: modelKeysService
            )
            XCTAssertFalse(ChatGPTAccount.isSignedIn(codexService: codexService, codexHome: home, modelKeysService: modelKeysService))
            XCTAssertEqual(ChatGPTSIWCOAuth.storedClientID(service: modelKeysService), "oaiapp_keep_me")
        }
    }

    func testSIWCMountsResponsesClientInPiLoopAndFastVoiceForRetryAndRedaction() async throws {
        try await withIsolatedServices {
            try saveCredential(expiresIn: 600, refresh: "test-refresh-old")

            // 1. PiLoop mounts ResponsesClient for SIWC (`openai` -> /v1/responses): retries 503 and redacts 403 body.
            let reply = FakeCompletions.responsesText("OK")
            ModelServerStub.responder = { _, _ in
                if ModelServerStub.requests.count == 1 {
                    return (503, "application/json", "private-siwc-upstream-body")
                }
                return (200, "text/event-stream", reply)
            }
            var delivered: [String] = []
            let recovered = try await runTextRequest { delivered.append($0) }
            XCTAssertEqual(recovered, .done)
            XCTAssertEqual(delivered, ["OK"])
            XCTAssertEqual(ModelServerStub.requests.count, 2)
            XCTAssertEqual(ModelServerStub.requests.last?.url?.path, "/v1/responses")

            ModelServerStub.responder = nil
            ModelServerStub.answer = (403, #"{"error":{"message":"private-siwc-secret Authorization: Bearer leak-me"}}"#)
            ModelServerStub.recordedReset()
            let forbidden = try await runTextRequest()
            guard case .failed(let message) = forbidden else {
                return XCTFail("Expected HTTP 403 failure, got \(forbidden)")
            }
            XCTAssertTrue(message.contains("HTTP 403"), message)
            XCTAssertFalse(message.contains("private-siwc-secret"))
            XCTAssertFalse(message.contains("leak-me"))

            // 2. FastVoiceActions.httpClient mounts ResponsesClient for both SIWC (`openai`) and Codex (`openai-codex`).
            let siwcModel = try XCTUnwrap(ModelProvider.chatgpt.piModel("gpt-6.1-terra"))
            XCTAssertEqual(siwcModel.provider, "openai")
            let siwcClient = FastVoiceActions.httpClient(for: .chatgpt, model: siwcModel, sessionID: "fast-siwc")
            XCTAssertTrue(siwcClient is ChatGPTAccount.ResponsesClient)

            let codexModel = try XCTUnwrap(ModelProvider.knownModel(provider: "openai-codex", id: "gpt-6.1-sol"))
            let codexClient = FastVoiceActions.httpClient(for: .chatgpt, model: codexModel, sessionID: "fast-codex")
            XCTAssertTrue(codexClient is ChatGPTAccount.ResponsesClient)

            let openAIKeyModel = try XCTUnwrap(ModelProvider.openai.piModel("gpt-6.1-terra"))
            let openAIKeyClient = FastVoiceActions.httpClient(for: .openai, model: openAIKeyModel, sessionID: "fast-openai")
            XCTAssertNil(openAIKeyClient)
        }
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }

    private func saveCredential(expiresIn: TimeInterval, refresh: String) throws {
        try ChatGPTAccount.save(OAuthCredentials(refresh: refresh, access: "test-access-old",
                                                  expires: Date().addingTimeInterval(expiresIn).timeIntervalSince1970 * 1000,
                                                  clientId: "test-registration"),
                                service: modelKeysService)
    }

    private func runTextRequest(onText: @escaping @MainActor (String) -> Void = { _ in }) async throws -> PiLoop.Outcome {
        let modelID = try XCTUnwrap(ModelProvider.chatgpt.models.first?.id)
        let model = try XCTUnwrap(ModelProvider.chatgpt.piModel(modelID))
        let loop = PiLoop(provider: .chatgpt, model: model, tools: []) { _ in
            .init(text: "No tools.", jpeg: nil, isError: true)
        }
        return await loop.run("Reply with OK.", instructions: "Be brief.", maxTurns: 1, onText: onText)
    }
}
