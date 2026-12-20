import AuthenticationServices
import Foundation
import PiSwiftAI
import SwiftUI

/// ChatGPT account state across dual-track credentials:
/// - Primary text sign-in: pure-Swift Sign in with ChatGPT (`ChatGPTSIWCOAuth`), stored in
///   `ModelKeys` (`model-key.chatgpt`) and used for text chat, decisions, naming, Fast Voice,
///   and dictation on `https://api.openai.com/v1/responses`.
/// - Native Live Voice (Codex V3): optional on-demand Codex Keychain account (`CodexAccount`),
///   which also serves as a fallback for text requests if no SIWC credential is stored.
enum ChatGPTAccount {
    @MainActor private static var renewal: (service: String, stored: String, task: Task<String?, Never>)?

    struct SignInRequired: LocalizedError {
        var errorDescription: String? { ChatGPTAccount.signInAgain }
    }

    struct HTTPFailure: LocalizedError {
        let statusCode: Int

        var errorDescription: String? {
            "(HTTP \(statusCode)): \(HTTPURLResponse.localizedString(forStatusCode: statusCode))"
        }
    }

    struct NetworkFailure: LocalizedError {
        let code: Int

        var errorDescription: String? {
            "(URLError \(code)): \(URLError(URLError.Code(rawValue: code)).localizedDescription)"
        }
    }

    struct ResponsesClient: ProviderHTTPClient {
        let transport: any ProviderHTTPClient
        let sleep: @Sendable (TimeInterval) async throws -> Void

        init(transport: any ProviderHTTPClient,
             sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
                 try await Task.sleep(for: .seconds($0))
             }) {
            self.transport = transport
            self.sleep = sleep
        }

        func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
            try await send(request, timeoutPolicy: .request)
        }

        func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse {
            var retries = 0
            while true {
                try Task.checkCancellation()
                var retryAfter: TimeInterval?
                do {
                    let response = try await transport.send(request, timeoutPolicy: timeoutPolicy)
                    if response.statusCode == 401 { throw SignInRequired() }
                    guard (200..<300).contains(response.statusCode) else {
                        retryAfter = Self.retryAfter(response.headers)
                        throw HTTPFailure(statusCode: response.statusCode)
                    }

                    // Even an SSE comment may precede reasoning or a tool call. Once any body
                    // bytes reach the adapter, replaying this request is no longer safe.
                    var iterator = response.body.makeAsyncIterator()
                    var first = try await iterator.next()
                    while first?.isEmpty == true { first = try await iterator.next() }
                    try Task.checkCancellation()
                    return ProviderHTTPResponse(statusCode: response.statusCode, headers: response.headers,
                                                body: Self.forward(first, remaining: iterator))
                } catch {
                    let failure = Self.safeFailure(error)
                    guard retries < 2, request.httpBodyStream == nil, Self.retryable(failure) else { throw failure }
                    if let retryAfter, retryAfter > 10 { throw failure }
                    let delay = max(retries == 0 ? 0.5 : 1, retryAfter ?? 0)
                    try await sleep(delay)
                    try Task.checkCancellation()
                    retries += 1
                }
            }
        }

        private static func forward(_ first: Data?, remaining: AsyncThrowingStream<Data, Error>.Iterator) -> AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        try Task.checkCancellation()
                        if let first { continuation.yield(first) }
                        var iterator = remaining
                        while let chunk = try await iterator.next() {
                            try Task.checkCancellation()
                            continuation.yield(chunk)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: safeFailure(error))
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        private static func safeFailure(_ error: Error) -> Error {
            if Task.isCancelled || error is CancellationError { return CancellationError() }
            if error is HTTPFailure || error is SignInRequired || error is NetworkFailure { return error }
            var cause = error as NSError
            for _ in 0..<8 {
                if cause.domain == NSURLErrorDomain || cause.domain == "kCFErrorDomainCFNetwork" {
                    if cause.code == URLError.cancelled.rawValue { return CancellationError() }
                    return NetworkFailure(code: cause.code)
                }
                guard let underlying = cause.userInfo[NSUnderlyingErrorKey] as? Error else { break }
                cause = underlying as NSError
            }
            return NetworkFailure(code: URLError.unknown.rawValue)
        }

        private static func retryable(_ error: Error) -> Bool {
            if let failure = error as? HTTPFailure { return [408, 429, 502, 503, 504].contains(failure.statusCode) }
            guard let failure = error as? NetworkFailure else { return false }
            return [URLError.networkConnectionLost, .timedOut, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet].contains(URLError.Code(rawValue: failure.code))
        }

        private static func retryAfter(_ headers: [String: String]) -> TimeInterval? {
            guard let raw = headers.first(where: { $0.key.caseInsensitiveCompare("Retry-After") == .orderedSame })?.value
                .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            if let seconds = TimeInterval(raw) { return seconds.isFinite && seconds >= 0 ? seconds : nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            return formatter.date(from: raw).map { max(0, $0.timeIntervalSinceNow) }
        }
    }

    static var signInAgain: String {
        AppLocalization.text(LocalizedStringResource("Sign in to ChatGPT again. Open Settings, then Models."))
    }

    static func decode(_ stored: String) -> OAuthCredentials? {
        try? JSONDecoder().decode(OAuthCredentials.self, from: Data(stored.utf8))
    }

    static func save(_ credentials: OAuthCredentials, service: String = ModelKeys.defaultService) throws {
        let data = try JSONEncoder().encode(credentials)
        try ModelKeys.save(String(decoding: data, as: UTF8.self), for: .chatgpt, service: service)
    }

    static var hasSIWCCredential: Bool {
        hasSIWCCredential()
    }

    static func hasSIWCCredential(storage: PokiStorage) -> Bool {
        hasSIWCCredential(service: storage.keychainService)
    }

    static func hasSIWCCredential(service: String = ModelKeys.defaultService) -> Bool {
        ModelKeys.key(.chatgpt, service: service).flatMap(decode)?.clientId?.isEmpty == false
    }

    static var hasCodexVoiceCredential: Bool {
        hasCodexVoiceCredential()
    }

    static func hasCodexVoiceCredential(storage: PokiStorage) -> Bool {
        hasCodexVoiceCredential(codexService: storage.codexService, codexHome: storage.codexHome)
    }

    static func hasCodexVoiceCredential(
        codexService: String = CodexAccount.defaultService,
        codexHome: URL = CodexAccount.home
    ) -> Bool {
        CodexAccount.hasStoredCredential(service: codexService, home: codexHome)
    }

    static var signedIn: Bool {
        isSignedIn()
    }

    static func isSignedIn(storage: PokiStorage) -> Bool {
        isSignedIn(
            codexService: storage.codexService,
            codexHome: storage.codexHome,
            modelKeysService: storage.keychainService
        )
    }

    static func isSignedIn(
        codexService: String = CodexAccount.defaultService,
        codexHome: URL = CodexAccount.home,
        modelKeysService: String = ModelKeys.defaultService
    ) -> Bool {
        hasSIWCCredential(service: modelKeysService)
            || CodexAccount.hasStoredCredential(service: codexService, home: codexHome)
    }

    @MainActor
    static func codexAccessToken(
        voice: CodexVoice = .shared,
        service: String = CodexAccount.defaultService,
        home: URL = CodexAccount.home
    ) async -> String? {
        guard let token = CodexAccount.readAccessToken(service: service, home: home) else { return nil }
        guard CodexAccount.expiresSoon(token) else { return token }
        do { try await voice.refreshAccount() } catch { return nil }
        guard let fresh = CodexAccount.readAccessToken(service: service, home: home), !CodexAccount.expiresSoon(fresh) else { return nil }
        return fresh
    }

    /// Removes the SIWC OAuth tokens while keeping the persisted `ext_agent_host_id` and
    /// `oaiapp_*` `client_id` so reconnecting reuses the same OpenAI app registration (#1065).
    static func signOut(service: String = ModelKeys.defaultService) throws {
        try ModelKeys.removeChatGPTSignIn(service: service)
    }

    /// Signs out only the Codex Live Voice (Codex V3) credentials, leaving any SIWC text
    /// credential untouched. Skips launching the Codex runtime when no Codex items exist.
    @MainActor
    static func signOutCodexVoice(
        voice: CodexVoice = .shared,
        codexService: String = CodexAccount.defaultService,
        codexHome: URL = CodexAccount.home
    ) async throws {
        let hasCodexItems = ((try? Keychain.readAll(service: codexService)) ?? [])
            .contains { $0.account.hasPrefix("cli|") }
        guard hasCodexItems || voice.isRunning else { return }

        CodexAccount.beginSignOut()
        defer { CodexAccount.endSignOut() }

        try CodexAccount.clearLegacyCredentials(service: codexService, home: codexHome)
        try await voice.signOut()
        try CodexAccount.clearStoredCredentials(service: codexService)
        ModelKeys.saved += 1
    }

    @MainActor
    static func signOutIncludingVoice(
        voice: CodexVoice = .shared,
        codexService: String = CodexAccount.defaultService,
        codexHome: URL = CodexAccount.home,
        modelKeysService: String = ModelKeys.defaultService
    ) async throws {
        try await signOutCodexVoice(voice: voice, codexService: codexService, codexHome: codexHome)
        try signOut(service: modelKeysService)
    }

    @MainActor
    static func accessToken(service: String = ModelKeys.defaultService) async -> String? {
        guard let stored = ModelKeys.key(.chatgpt, service: service), let credential = decode(stored),
              credential.clientId?.isEmpty == false else { return nil }
        let now = Date().timeIntervalSince1970 * 1000
        if credential.expires > now + 60_000 || credential.refresh.isEmpty && credential.expires > now {
            return credential.access
        }
        guard !credential.refresh.isEmpty else { return nil }

        // A new chat asks for a title and a reply at the same time. Both need the same rotated token.
        let task: Task<String?, Never>
        if let renewal, renewal.service == service, renewal.stored == stored {
            task = renewal.task
        } else {
            task = Task {
                defer { if renewal?.service == service && renewal?.stored == stored { renewal = nil } }
                do {
                    let fresh = try await refreshOpenAIChatGPTToken(credential)
                    guard ModelKeys.key(.chatgpt, service: service) == stored else { return nil }
                    try save(fresh, service: service)
                    return fresh.access
                } catch {
                    if ChatGPTSIWCOAuth.isInvalidClientErrorText(error.localizedDescription) {
                        try? ChatGPTSIWCOAuth.clearClientID(service: service)
                    }
                    return nil
                }
            }
            renewal = (service, stored, task)
        }
        guard let access = await task.value, ModelKeys.key(.chatgpt, service: service).flatMap(decode)?.access == access else { return nil }
        return access
    }

}

struct ChatGPTSignIn: View {
    enum Mode: Equatable {
        /// Primary pure-Swift Sign in with ChatGPT for text chat, decisions, naming, Fast Voice, and dictation.
        case text
        /// On-demand Codex authorization for native ChatGPT Live Voice (Codex V3).
        case codexVoice
    }

    @Environment(\.dismiss) private var dismiss
    var mode: Mode = .text
    var onSignedIn: () -> Void = {}
    @State private var working = false
    @State private var problem: String?
    @State private var browser: ChatGPTBrowserSession?
    @State private var signInTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                if let authorization = CodexVoice.shared.authorization {
                    Section {
                        Text(verbatim: authorization.code)
                            .font(.title2.monospaced())
                            .textSelection(.enabled)
                        Link("Continue to ChatGPT", destination: authorization.url)
                    } header: {
                        Text("Device Code")
                            .settingsHeader()
                    } footer: {
                        Text("Enter this code on the ChatGPT page to sign in for text chat and live voice.")
                            .settingsFooter()
                    }
                } else {
                    Section {
                        HStack {
                            Button("Continue with ChatGPT") {
                                if mode == .codexVoice {
                                    authorizeCodex(.browser(openCodexBrowser))
                                } else {
                                    authorizeSIWC()
                                }
                            }
                            .disabled(working)
                            .accessibilityIdentifier("chatgpt.sign-in.browser")
                            if working {
                                Spacer()
                                ProgressView()
                            }
                        }
                    } footer: {
                        if mode == .codexVoice {
                            Text("Authorize ChatGPT Live Voice to talk with Poki using your ChatGPT subscription. Your sign-in stays in this iPhone’s Keychain.")
                                .settingsFooter()
                        } else {
                            Text("Use your ChatGPT subscription for text chat. Live voice can be authorized separately. Your sign-in stays in this iPhone’s Keychain.")
                                .settingsFooter()
                        }
                    }
                    Section {
                        DisclosureGroup("Other Sign-In Methods") {
                            if mode == .text {
                                Button("Authorize Live Voice") { authorizeCodex(.browser(openCodexBrowser)) }
                                    .accessibilityIdentifier("chatgpt.sign-in.codex-browser")
                            }
                            Button("Use a Device Code") { authorizeCodex(.deviceCode) }
                                .accessibilityIdentifier("chatgpt.sign-in.device-code")
                        }
                        .disabled(working)
                        .accessibilityIdentifier("chatgpt.sign-in.other")
                    }
                }
                if let problem { Text(verbatim: problem).foregroundStyle(Color(.systemRed)) }
                if mode == .codexVoice {
                    if ChatGPTAccount.hasCodexVoiceCredential {
                        Section { Button("Sign Out of Live Voice", role: .destructive, action: signOutVoiceOnly).disabled(working) }
                    }
                } else if ChatGPTAccount.signedIn {
                    Section { Button("Sign Out", role: .destructive, action: signOut).disabled(working) }
                }
            }
            .navigationTitle(Text(verbatim: "ChatGPT"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancel() } } }
            .interactiveDismissDisabled(working)
        }
    }

    private func cancel() {
        signInTask?.cancel()
        signInTask = nil
        closeBrowser()
        CodexVoice.shared.cancelLogin()
        dismiss()
    }

    private func authorizeSIWC() {
        guard !working else { return }
        problem = nil
        working = true
        signInTask = Task {
            defer {
                closeBrowser()
                signInTask = nil
                working = false
            }
            do {
                _ = try await ChatGPTSIWCOAuth.signIn(
                    openBrowser: openSIWCBrowser,
                    closeBrowser: closeBrowser
                )
                ModelKeys.selectedProvider = .chatgpt
                // The plan's model list is read now, not after a failed read's wait.
                ModelCatalog.clearFailures(.chatgpt)
                Task { await ModelCatalog.refreshStale() }
                closeBrowser()
                onSignedIn()
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                problem = AppLocalization.text("Could not sign in to ChatGPT. Try again.")
            }
        }
    }

    private func authorizeCodex(_ method: CodexVoice.LoginMethod) {
        guard !working else { return }
        problem = nil
        working = true
        signInTask = Task {
            defer {
                closeBrowser()
                signInTask = nil
                working = false
            }
            do {
                try await CodexVoice.shared.authorize(method)
                guard CodexAccount.accessToken != nil else { throw CodexVoice.Failure.signIn }
                if mode == .text || !ModelKeys.hasUsableKey {
                    ModelKeys.selectedProvider = .chatgpt
                } else {
                    ModelKeys.saved += 1
                }
                // The plan's model list is read now, not after a failed read's wait.
                ModelCatalog.clearFailures(.chatgpt)
                Task { await ModelCatalog.refreshStale() }
                closeBrowser()
                onSignedIn()
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                problem = AppLocalization.text("Could not sign in to ChatGPT. Try again.")
            }
        }
    }

    private func openSIWCBrowser(_ url: URL, onClose: @escaping @MainActor (ChatGPTBrowserSession.Outcome) -> Void) throws {
        guard let anchor = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { throw ChatGPTSIWCOAuth.Failure.browserUnavailable }
        let next = ChatGPTBrowserSession(anchor: anchor)
        browser = next
        try next.open(url, onClose: onClose)
    }

    private func openCodexBrowser(_ url: URL) throws {
        guard let anchor = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { throw CodexVoice.Failure.signIn }
        let next = ChatGPTBrowserSession(anchor: anchor)
        browser = next
        try next.open(url) { outcome in
            // A returned sheet means the sign-in server finished. Its result arrives as login/completed.
            guard outcome != .returned else { return }
            CodexVoice.shared.cancelLogin()
            if outcome == .failed { problem = AppLocalization.text("Could not sign in to ChatGPT. Try again.") }
        }
    }

    private func closeBrowser() {
        browser?.close()
        browser = nil
    }

    private func signOut() {
        working = true
        Task {
            defer { working = false }
            do {
                try await ChatGPTAccount.signOutIncludingVoice()
                dismiss()
            } catch {
                problem = AppLocalization.text("Could not sign out of ChatGPT. Try again.")
            }
        }
    }

    private func signOutVoiceOnly() {
        working = true
        Task {
            defer { working = false }
            do {
                try await ChatGPTAccount.signOutCodexVoice()
                dismiss()
            } catch {
                problem = AppLocalization.text("Could not sign out of ChatGPT. Try again.")
            }
        }
    }
}

@MainActor
final class ChatGPTBrowserSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// Both the pure-Swift SIWC callback listener and the Codex sign-in server redirect the
    /// browser here once the callback completes, on success and on failure. OpenAI only accepts
    /// the http loopback redirect for these clients.
    nonisolated static let callbackScheme = "poki-chatgpt"

    enum Outcome: Equatable { case returned, cancelled, failed }

    private let anchor: ASPresentationAnchor
    private var session: ASWebAuthenticationSession?

    init(anchor: ASPresentationAnchor) { self.anchor = anchor }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }

    static func outcome(callbackURL: URL?, error: Error?) -> Outcome {
        if let callbackURL, callbackURL.scheme == callbackScheme { return .returned }
        if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return .cancelled }
        return .failed
    }

    func open(_ url: URL, onClose: @escaping @MainActor (Outcome) -> Void) throws {
        let next = ASWebAuthenticationSession(url: url, callback: .customScheme(Self.callbackScheme)) { [weak self] callbackURL, error in
            let outcome = Self.outcome(callbackURL: callbackURL, error: error)
            Task { @MainActor in
                guard let self, self.session != nil else { return }
                self.session = nil
                onClose(outcome)
            }
        }
        next.presentationContextProvider = self
        session = next
        guard next.start() else {
            session = nil
            throw CodexVoice.Failure.signIn
        }
    }

    func close() {
        let closing = session
        session = nil
        closing?.cancel()
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

#if DEBUG && targetEnvironment(simulator)
/// Simulator test runs only: `SIMCTL_CHILD_POKI_TEST_CREDENTIAL=<file>` names a JSON file on the Mac,
/// `{"provider": "chatgpt"|"anthropic"|…, "model"?: id, "secret": key or credential JSON}`. It is read
/// once at launch into the keychain and the provider is selected. Nothing is printed.
enum TestCredential {
    static func importIfGiven() {
        guard let path = ProcessInfo.processInfo.environment["POKI_TEST_CREDENTIAL"],
              let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let provider = (json["provider"] as? String).flatMap(ModelProvider.init(rawValue:)),
              let secret = json["secret"] as? String else { return }
        try? ModelKeys.save(secret, for: provider)
        ModelKeys.selectedProvider = provider
        if let model = json["model"] as? String { ModelKeys.selectedModel = model }
    }
}
#endif
