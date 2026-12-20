import Foundation
import PiSwiftAgent
import PiSwiftAI
import PokiCore

/// The chat's model loop: pi's agent loop (PiSwiftAgent from xibbon/PiSwift, MIT, a Swift port of
/// pi-mono's pi-agent-core) with the providers of PiSwiftAI, on this iPhone. The prompt and the tools
/// are the chat's `Harness` (the Mac Poki Agent's); each tool call goes back to `ChatModel.perform`, so
/// look, do and status run through PokiCore with its approval rules and report_plan and finish_task
/// drive the plan bubble as before.
///
/// One loop holds one conversation, on one provider and model. Another model starts a new loop that
/// carries the messages over; pi converts them between providers.
@MainActor
final class PiLoop {
    enum Outcome: Equatable { case done, waitingForReply, stopped, authorizationDeclined, manualUnlockRequired, overTurns, stuck, failed(String) }

    enum GoogleMediaResolution: String, Equatable, Sendable {
        case low = "MEDIA_RESOLUTION_LOW"
        case medium = "MEDIA_RESOLUTION_MEDIUM"
        case high = "MEDIA_RESOLUTION_HIGH"
    }

    struct RequestOptions: Equatable, Sendable {
        var thinkingLevel: PiSwiftAgent.ThinkingLevel = .low
        var maxToolResultImages: Int? = nil
        var googleMediaResolution: GoogleMediaResolution? = nil
        var includeThoughts: Bool = true
        var usesModelDefaultThinking: Bool = false

        init(
            thinkingLevel: PiSwiftAgent.ThinkingLevel = .low,
            maxToolResultImages: Int? = nil,
            googleMediaResolution: GoogleMediaResolution? = nil,
            includeThoughts: Bool = true,
            usesModelDefaultThinking: Bool = false
        ) {
            self.thinkingLevel = thinkingLevel
            self.maxToolResultImages = maxToolResultImages
            self.googleMediaResolution = googleMediaResolution
            self.includeThoughts = includeThoughts
            self.usesModelDefaultThinking = usesModelDefaultThinking
        }

        static let standard = RequestOptions(usesModelDefaultThinking: true)

        nonisolated func resolvedThinkingLevel(for model: Model) -> PiSwiftAgent.ThinkingLevel {
            usesModelDefaultThinking ? PiLoop.defaultThinkingLevel(for: model) : thinkingLevel
        }
    }

    nonisolated static func isFastNoThinkingOpenAIModel(_ id: String) -> Bool {
        let lower = id.lowercased()
        let slug = lower.split(separator: "/").last.map(String.init) ?? lower
        return slug.hasPrefix("gpt-6.1-terra") || slug.hasPrefix("gpt-6-luna")
            || slug.hasPrefix("gpt-5-nano") || slug.hasPrefix("gpt-4o-mini")
    }

    nonisolated static func defaultThinkingLevel(for model: Model) -> PiSwiftAgent.ThinkingLevel {
        if !model.reasoning || isFastNoThinkingOpenAIModel(model.id) {
            return .off
        }
        return .low
    }

    /// Normalizes Responses payloads for fast no-thinking OpenAI models (`gpt-6.1-terra`, `gpt-6-luna`,
    /// `gpt-5-nano`, `gpt-4o-mini`) when thinking is `.off`: enforces `reasoning: {"effort": "none"}`,
    /// strips `reasoning.encrypted_content` from `include`, and removes Codex's `configuration_update`
    /// fallback item so Codex requests do not revert to `effort: "medium"` + `"summary": "auto"`.
    nonisolated static func openAITerraOffOptions(
        _ original: SimpleStreamOptions,
        provider: ModelProvider,
        model: Model,
        thinkingLevel: PiSwiftAgent.ThinkingLevel
    ) -> SimpleStreamOptions {
        guard thinkingLevel == .off, isFastNoThinkingOpenAIModel(model.id) else { return original }
        guard model.api == .openAIResponses || model.api == .openAICodexResponses else { return original }
        let eligibleProvider: Bool = switch provider {
        case .openai, .chatgpt:
            true
        case .custom:
            URL(string: model.baseUrl)?.host?.lowercased() == "api.openai.com"
        case .anthropic, .deepseek, .gemini, .openrouter:
            false
        }
        guard eligibleProvider else { return original }

        var options = original
        options.reasoning = nil
        let previous = options.onPayload
        options.onPayload = { payload in
            let input = try await previous?(payload) ?? payload
            guard var body = try JSONSerialization.jsonObject(with: Data(input.json.utf8)) as? [String: Any] else {
                return input
            }
            body["reasoning"] = ["effort": "none"] as [String: Any]
            if var include = body["include"] as? [String] {
                include.removeAll { $0 == "reasoning.encrypted_content" }
                if include.isEmpty {
                    body.removeValue(forKey: "include")
                } else {
                    body["include"] = include
                }
            }
            if var items = body["input"] as? [[String: Any]] {
                items.removeAll { item in
                    guard item["type"] as? String == "configuration_update",
                          let config = item["configuration"] as? [String: Any],
                          let reasoning = config["reasoning"] as? [String: Any],
                          reasoning["effort"] as? String == "none" else {
                        return false
                    }
                    return true
                }
                body["input"] = items
            }
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            return PayloadSnapshot(json: String(decoding: data, as: UTF8.self))
        }
        return options
    }

    /// Attaches OpenRouter's sticky-session routing header without forwarding OpenAI's
    /// `prompt_cache_key` field (which `sessionCacheKey` intentionally omits for OpenRouter).
    nonisolated static func openRouterSessionHeaders(
        provider: ModelProvider,
        sessionID: String?,
        headers: ProviderHeaders?
    ) -> ProviderHeaders? {
        guard provider == .openrouter, let sessionID, !sessionID.isEmpty else { return headers }
        var merged = headers ?? [:]
        merged["x-session-id"] = sessionID
        return merged
    }

    /// This many steps in a row with the same call and the same screen end the task as stuck.
    nonisolated static let stallSteps = 6

    nonisolated static func routerFlashOptions(_ original: SimpleStreamOptions, provider: ModelProvider, id: String) -> SimpleStreamOptions {
        guard provider == .openrouter, id == "deepseek/deepseek-v4.1-flash" else { return original }
        var options = original
        options.reasoning = nil
        let previous = options.onPayload
        options.onPayload = { payload in
            let input = try await previous?(payload) ?? payload
            guard var body = try JSONSerialization.jsonObject(with: Data(input.json.utf8)) as? [String: Any] else {
                throw CocoaError(.propertyListReadCorrupt)
            }
            body.removeValue(forKey: "reasoning_effort")
            body["reasoning"] = ["effort": "none", "exclude": true] as [String: Any]
            var routing = body["provider"] as? [String: Any] ?? [:]
            routing["sort"] = "latency"
            body["provider"] = routing
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            return PayloadSnapshot(json: String(decoding: data, as: UTF8.self))
        }
        return options
    }
    nonisolated static let stallPairs = 4

    let provider: ModelProvider
    let model: Model
    let sessionID: String
    let inSplitView: Bool
    let requestOptions: RequestOptions
    private let agent: Agent
    private let toolVariants: [ToolVariant]
    private let toolPolicy = ToolPolicy()
    private let gate = StopGate()
    private let terminalBox = TerminalShortCircuitBox()
    /// A custom address's HTTP client, which repairs a doubled `data:` stream and keeps what the address
    /// answered for the log.
    private let endpoint: CustomEndpointClient?
    private let diagnosticClientBox = DiagnosticClientBox()
    private let stall = StallWatch()
    /// The connectors' tools for the message under way (Settings › Connectors), beside the phone's.
    private let shelf = ToolShelf()
    var connectorTools: [AgentTool] {
        get { shelf.tools }
        set { shelf.tools = newValue }
    }

    private struct FinishToolCache: @unchecked Sendable {
        private final class Store: @unchecked Sendable {
            let lock = NSLock()
            var tools: [Harness.ResultCardMode: AgentTool] = [:]
        }
        private let store = Store()
        private let execute: AgentToolExecute

        init(execute: @escaping AgentToolExecute) { self.execute = execute }

        func tool(resultCardMode: Harness.ResultCardMode) -> AgentTool {
            if let cached = store.lock.withLock({ store.tools[resultCardMode] }) { return cached }
            let spec = Harness.finishTask(resultCardMode: resultCardMode)
            let built = AgentTool(label: spec.name, name: spec.name, description: spec.description,
                                  parameters: spec.schema.mapValues { AnyCodable($0) }, execute: execute)
            return store.lock.withLock {
                if let existing = store.tools[resultCardMode] { return existing }
                store.tools[resultCardMode] = built
                return built
            }
        }
    }

    private enum ToolVariant: Sendable {
        case standard(withMemory: AgentTool, withoutMemory: AgentTool)
        case finish(FinishToolCache)
    }

    private final class ToolPolicy: @unchecked Sendable {
        private let lock = NSLock()
        private var includeMemoryAttribution = true
        private var includeCountedScroll = true
        private var includeCountedScrollReply = true
        private var includeAskUser = false
        private var rendersCards = true
        private var resultCardMode: Harness.ResultCardMode = .all

        func set(includeMemoryAttribution: Bool,
                 includeCountedScroll: Bool,
                 includeCountedScrollReply: Bool,
                 includeAskUser: Bool,
                 rendersCards: Bool,
                 resultCardMode: Harness.ResultCardMode) {
            lock.withLock {
                self.includeMemoryAttribution = includeMemoryAttribution
                self.includeCountedScroll = includeCountedScroll
                self.includeCountedScrollReply = includeCountedScrollReply
                self.includeAskUser = includeAskUser
                self.rendersCards = rendersCards
                self.resultCardMode = resultCardMode
            }
        }

        func observeApp(_ bundleID: String) {
            lock.withLock {
                guard rendersCards else { return }
                resultCardMode = resultCardMode.including(app: bundleID)
            }
        }

        func disableAskUser() {
            lock.withLock { includeAskUser = false }
        }

        func current() -> (memoryAttribution: Bool, countedScroll: Bool, countedScrollReply: Bool, askUser: Bool, resultCardMode: Harness.ResultCardMode) {
            lock.withLock { (includeMemoryAttribution, includeCountedScroll, includeCountedScrollReply, includeAskUser, resultCardMode) }
        }
    }

    var signature: String { "pi:\(provider.rawValue)/\(model.id)" }
    var messages: [AgentMessage] { agent.state.messages }
    var hasCurrentCustomBackups: Bool {
        guard let endpoint else { return true }
        return endpoint.backups == CustomEndpointClient.backupAddresses(for: model)
    }

    /// Keep custom provider requests identified as Poki without imitating another client.
    static func clientIdentity(version: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) -> ClientIdentity {
        let cleanVersion = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = "Poki/\(cleanVersion.flatMap { $0.isEmpty ? nil : $0 } ?? "dev")"
        return ClientIdentity(
            userAgent: .custom(agent),
            attribution: .value(ClientAttribution(name: "Poki", url: "https://github.com/JosssphZhou/poki"))
        )
    }

    /// Only forward `sessionId` to providers confirmed to accept OpenAI's `prompt_cache_key`
    /// and session-routing headers. Arbitrary custom gateways frequently reject unknown Responses
    /// parameters with HTTP 400 (`unsupported_parameter`), so custom endpoints receive `sessionId`
    /// only when targeting official `api.openai.com`.
    nonisolated static func sessionCacheKey(for provider: ModelProvider, model: Model, sessionID: String?) -> String? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        switch provider {
        case .openai, .chatgpt:
            return sessionID
        case .custom:
            return URL(string: model.baseUrl)?.host?.lowercased() == "api.openai.com" ? sessionID : nil
        case .deepseek:
            // DeepSeek caches matching prefixes automatically, without a session key.
            // Its Chat Completions API does not document OpenAI's prompt_cache_key.
            // https://api-docs.deepseek.com/guides/kv_cache/
            return nil
        case .anthropic, .gemini, .openrouter:
            return nil
        }
    }

    /// Keep four to seven results intact, one older batch brief, and the latest image
    /// known at the batch boundary. Its text stays brief even after it leaves the window.
    /// Positions distinguish repeated call IDs; call/result pairs are evicted together.
    /// Batches change every four results so appending a turn keeps the sent prefix stable.
    private nonisolated static func windowedToolResults(_ messages: [PiSwiftAI.Message]) -> [PiSwiftAI.Message] {
        let results = messages.enumerated().compactMap { index, message -> (index: Int, result: ToolResultMessage)? in
            if case .toolResult(let result) = message { return (index, result) }
            return nil
        }
        let batchSize = 4
        guard results.count >= batchSize * 2 else { return messages }
        let fullStart = ((results.count - batchSize) / batchSize) * batchSize
        let briefStart = max(0, fullStart - batchSize)
        var evicted = Set(results.prefix(briefStart).map(\.index))
        var abbreviated = Set(results[briefStart..<fullStart].map(\.index))
        let imageIndex = results.prefix(fullStart + batchSize).last(where: { item in
            item.result.content.contains { if case .image = $0 { return true }; return false }
        })?.index
        if let imageIndex, evicted.remove(imageIndex) != nil { abbreviated.insert(imageIndex) }

        var pending: [String: [(message: Int, block: Int)]] = [:]
        var evictedCalls: [Int: Set<Int>] = [:]
        for (index, message) in messages.enumerated() {
            switch message {
            case .assistant(let assistant):
                for (blockIndex, block) in assistant.content.enumerated() {
                    if case .toolCall(let call) = block { pending[call.id, default: []].append((index, blockIndex)) }
                }
            case .toolResult(let result):
                guard let call = pending[result.toolCallId]?.first else { continue }
                pending[result.toolCallId]?.removeFirst()
                if evicted.contains(index) { evictedCalls[call.message, default: []].insert(call.block) }
            default:
                break
            }
        }
        return messages.enumerated().compactMap { index, message in
            switch message {
            case .assistant(var assistant):
                if let removed = evictedCalls[index] {
                    let content = assistant.content.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
                    if !content.contains(where: { if case .toolCall = $0 { return true }; return false }) { return nil }
                    assistant.content = content
                }
                return .assistant(assistant)
            case .toolResult(var result):
                if evicted.contains(index) { return nil }
                if abbreviated.contains(index) {
                    let text = result.content.compactMap { block -> String? in
                        if case .text(let text) = block { return text.text }
                        return nil
                    }.joined(separator: "\n")
                    let brief = text.count > 512
                        ? String(text.prefix(384)) + "\n[Older tool output abbreviated]\n" + String(text.suffix(128))
                        : text
                    let images = index == imageIndex
                        ? result.content.filter { if case .image = $0 { return true }; return false } : []
                    result.content = [.text(TextContent(text: brief))] + images
                    result.details = nil
                }
                return .toolResult(result)
            default:
                return message
            }
        }
    }

    /// Limits total tool-result images in the outgoing request to the latest `maxImages` screenshots
    /// while preserving all older tool text and leaving the kept image bytes untouched.
    nonisolated static func limitingToolResultImages(_ messages: [PiSwiftAI.Message], maxImages: Int) -> [PiSwiftAI.Message] {
        guard maxImages >= 0 else { return messages }
        var positions: [(messageIndex: Int, blockIndex: Int)] = []
        for (messageIndex, message) in messages.enumerated() {
            guard case .toolResult(let result) = message else { continue }
            for (blockIndex, block) in result.content.enumerated() {
                if case .image = block {
                    positions.append((messageIndex, blockIndex))
                }
            }
        }
        guard positions.count > maxImages else { return messages }
        var keptByMessage: [Int: Set<Int>] = [:]
        for kept in positions.suffix(maxImages) {
            keptByMessage[kept.messageIndex, default: []].insert(kept.blockIndex)
        }
        return messages.enumerated().map { messageIndex, message in
            guard case .toolResult(var result) = message else { return message }
            let keptBlocks = keptByMessage[messageIndex] ?? []
            var strippedImage = false
            var filtered: [ContentBlock] = []
            filtered.reserveCapacity(result.content.count)
            for (blockIndex, block) in result.content.enumerated() {
                if case .image = block, !keptBlocks.contains(blockIndex) {
                    strippedImage = true
                    continue
                }
                filtered.append(block)
            }
            guard strippedImage else { return message }
            let hasText = filtered.contains { if case .text = $0 { return true }; return false }
            if !hasText {
                filtered.insert(.text(TextContent(text: "[Older screenshot omitted]")), at: 0)
            }
            result.content = filtered
            return .toolResult(result)
        }
    }

    /// Applies Google Generative AI v1beta mediaResolution and includeThoughts overrides on the
    /// assembled request payload without altering thinkingLevel enum casing.
    nonisolated static func applyGoogleRequestOptions(_ payload: PayloadSnapshot, options: RequestOptions) -> PayloadSnapshot {
        guard options.googleMediaResolution != nil || !options.includeThoughts else { return payload }
        guard let rawData = payload.json.data(using: .utf8),
              var dict = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            return payload
        }
        var generationConfig = (dict["generationConfig"] as? [String: Any]) ?? [:]
        var changed = false
        if let resolution = options.googleMediaResolution {
            generationConfig["mediaResolution"] = resolution.rawValue
            changed = true
        }
        if !options.includeThoughts,
           var thinkingConfig = generationConfig["thinkingConfig"] as? [String: Any] {
            thinkingConfig["includeThoughts"] = false
            generationConfig["thinkingConfig"] = thinkingConfig
            changed = true
        }
        guard changed else { return payload }
        dict["generationConfig"] = generationConfig
        guard let encoded = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return payload
        }
        return PayloadSnapshot(json: String(decoding: encoded, as: UTF8.self))
    }

    convenience init(provider: ModelProvider, model: Model, tools: [ToolSpec], inSplitView: Bool = false, sessionId: String? = nil,
                     carrying messages: [AgentMessage] = [],
                     requestOptions: RequestOptions = .standard,
                     perform: @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer) {
        self.init(provider: provider, model: model, sessionID: sessionId ?? "", tools: tools,
                  inSplitView: inSplitView, carrying: messages, requestOptions: requestOptions, perform: perform)
    }

    init(provider: ModelProvider, model: Model, sessionID: String, tools: [ToolSpec], inSplitView: Bool = false, carrying messages: [AgentMessage] = [],
         requestOptions: RequestOptions = .standard,
         perform: @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer) {
        self.provider = provider
        self.model = model
        self.sessionID = sessionID
        self.inSplitView = inSplitView
        self.requestOptions = requestOptions
        let gate = self.gate
        let terminalBox = self.terminalBox
        let endpoint = provider == .custom ? CustomEndpointClient(for: model, sessionID: sessionID) : nil
        self.endpoint = endpoint
        let diagnosticClientBox = self.diagnosticClientBox
        let stall = self.stall
        let shelf = self.shelf
        let grants = HistoryDeliveryGrants()
        let policy = self.toolPolicy
        let variants = tools.map { spec -> ToolVariant in
            let execute: AgentToolExecute = { id, params, signal, _ in
                if gate.stopped { return Self.result(PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true)) }
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                let arguments = (try? encoder.encode(params)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                // pi runs its loop in tasks of its own, so stop() reaches the call under way only through
                // `signal`: cancelling the call stops a `do` before its next action.
                let revision = spec.name == "screen_history" ? HistoryCapture.agentQueryRevision : nil
                if spec.name == "screen_history" { grants.record(id, revision: revision) }
                let trace = ChatStepTiming.current
                let action = trace.map { "action=\($0.nextAction()) tool=\(spec.name)" } ?? ""
                trace?.record("action_start", action)
                let call = Task { @MainActor in
                    guard !gate.stopped, !PhoneOperationCancellation.stopped else {
                        return PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true)
                    }
                    return await perform(ToolCall(id: id, name: spec.name, arguments: arguments))
                }
                let forget = signal?.onCancel { call.cancel() }
                defer { forget?() }
                let rawAnswer = await call.value
                let answer = spec.name == "screen_history"
                    ? HistoryCapture.validateAgentAnswer(rawAnswer, revision: revision) : rawAnswer
                trace?.record("action_end", "\(action) ok=\(!answer.isError)")
                // The call and what it left on the screen, so a task that keeps working is told from a
                // loop: the arguments have sorted keys, and the screen has no clock or read time in it.
                if spec.name == Harness.countedScrollReplyTool, !answer.isError {
                    gate.end(.waitingForReply)
                } else if answer.automationAuthorizationDeclined {
                    gate.end(.authorizationDeclined)
                } else if answer.manualUnlockRequired {
                    gate.end(.manualUnlockRequired)
                } else if spec.name == Harness.askUser.name || answer.waitingForOwner {
                    stall.reset()
                } else if stall.record(call: "\(spec.name)\n\(arguments)", screen: answer.screen ?? answer.text) {
                    gate.end(.stuck)
                }
                if let evaluator = terminalBox.currentEvaluator, !gate.stopped {
                    let executedCall = ToolCall(id: id, name: spec.name, arguments: arguments)
                    let summary = await MainActor.run { evaluator(executedCall, answer) }
                    if let summary, !summary.isEmpty {
                        terminalBox.record(summary: summary)
                    } else {
                        terminalBox.clearSummary()
                    }
                }
                return Self.result(answer)
            }
            if spec.name == "finish_task" {
                return .finish(FinishToolCache(execute: execute))
            }
            let stripped = Harness.withoutActionMemoryIDs(spec)
            let withMemory = AgentTool(label: spec.name, name: spec.name, description: spec.description,
                                       parameters: spec.schema.mapValues { AnyCodable($0) }, execute: execute)
            let withoutMemory = AgentTool(label: stripped.name, name: stripped.name, description: stripped.description,
                                          parameters: stripped.schema.mapValues { AnyCodable($0) }, execute: execute)
            return .standard(withMemory: withMemory, withoutMemory: withoutMemory)
        }
        toolVariants = variants
        // agent/pi-session.mjs: low thinking for reasoning models, off for fast no-thinking models.
        // Pi copies the tool list at prompt start; prepareRequest updates its *live* context each turn.
        let effectiveThinkingLevel = requestOptions.resolvedThinkingLevel(for: model)
        agent = Agent(AgentOptions(
            initialState: AgentState(model: model, thinkingLevel: effectiveThinkingLevel,
                                     tools: Self.availableTools(variants, allowed: HistoryCapture.agentQueryAllowed,
                                                                includeMemoryAttribution: true,
                                                                includeCountedScroll: true,
                                                                includeCountedScrollReply: true,
                                                                includeAskUser: true,
                                                                resultCardMode: .all),
                                     messages: messages),
            streamFn: { model, transcript, options in
                if provider.signsIn, options.apiKey == nil { throw ChatGPTAccount.SignInRequired() }
                // API credentials may have suspended after prepareRequest. Recheck at
                // the last request boundary too; never add a tool the live context lacks.
                let revision = HistoryCapture.agentQueryRevision
                let allowed = revision != nil && getCurrentTools(transcript.messages).contains { $0.name == "screen_history" }
                var messages = transcript.messages.map { message -> PiSwiftAI.Message in
                    guard case .toolResult(let result) = message else { return message }
                    return .toolResult(grants.validated(result, revision: revision))
                }
                messages = Self.windowedToolResults(messages)
                if let maxImages = requestOptions.maxToolResultImages, maxImages >= 0 {
                    messages = Self.limitingToolResultImages(messages, maxImages: maxImages)
                }
                if let index = messages.indices.first, case .system(var system) = messages[index],
                   case .text(let text) = system.content {
                    system.content = .text(Harness.historyInstructions(text, allowed: allowed))
                    messages[index] = .system(system)
                }
                if !allowed, getCurrentTools(messages).contains(where: { $0.name == "screen_history" }) {
                    messages.append(.system(SystemMessage(content: .text(""), toolsRemoved: [ToolReference(name: "screen_history")])))
                }
                messages = Self.withoutRevokedPersonalContext(messages, offered: SensesContext.offeredNow)
                var options = Self.routerFlashOptions(options, provider: provider, id: model.id)
                options = Self.openAITerraOffOptions(options, provider: provider, model: model, thinkingLevel: effectiveThinkingLevel)
                options.headers = Self.openRouterSessionHeaders(provider: provider, sessionID: sessionID, headers: options.headers)
                if let endpoint { options.httpClient = endpoint }
                if provider == .custom {
                    // PiSwift uses sessionId for both OpenCode's routing header and
                    // the OpenAI Responses prompt_cache_key. Generic compatible
                    // gateways may reject that extra JSON field, even when their
                    // connection check succeeds. Preserve the SDK's narrowly scoped
                    // OpenCode header, and only forward prompt_cache_key to official
                    // api.openai.com endpoints.
                    options.headers = openCodeSessionHeaders(
                        model: model, sessionId: sessionID, headers: options.headers)
                    options.sessionId = Self.sessionCacheKey(for: provider, model: model, sessionID: sessionID)
                }
                if model.api == .googleGenerativeAI {
                    options.httpClient = GeminiRetryTransport(
                        underlying: options.httpClient ?? DefaultProviderHTTPClient(env: options.env))
                    options.maxRetries = 2
                    options.maxRetryDelayMs = 60_000
                    if requestOptions.googleMediaResolution != nil || !requestOptions.includeThoughts {
                        let existingOnPayload = options.onPayload
                        options.onPayload = { payload in
                            let base = try await existingOnPayload?(payload) ?? payload
                            return Self.applyGoogleRequestOptions(base, options: requestOptions)
                        }
                    }
                }
                if provider.signsIn {
                    options.httpClient = ChatGPTAccount.ResponsesClient(transport: DefaultProviderHTTPClient(env: options.env))
                }
                let diagnosticClient = LocalModelDiagnosticHTTPClient(
                    flow: "chat",
                    provider: provider.rawValue,
                    model: model.id,
                    apiKey: options.apiKey,
                    storage: .live,
                    underlying: options.httpClient ?? DefaultProviderHTTPClient(env: options.env)
                )
                diagnosticClientBox.set(diagnosticClient)
                options.httpClient = diagnosticClient
                if let trace = ChatStepTiming.current {
                    if model.api == .openAIResponses {
                        let onPayload = options.onPayload
                        options.onPayload = { payload in
                            let updated = try await onPayload?(payload)
                            trace.record("model_request", "boundary=payload_ready bytes=\((updated ?? payload).json.utf8.count)")
                            return updated
                        }
                    } else {
                        trace.record("model_request", "boundary=provider_handoff")
                    }
                }
                if model.api == .googleGenerativeAI {
                    return try streamGeminiWithRetry(model: model, context: Context(messages: messages), options: options)
                }
                return try streamSimple(model: model, context: Context(messages: messages), options: options)
            },
            sessionId: Self.sessionCacheKey(for: provider, model: model, sessionID: sessionID),
            identity: provider == .custom ? Self.clientIdentity() : nil,
            getApiKey: { _ in await ModelCredential.apiKey(for: provider, piProvider: model.provider) },
            toolExecution: .sequential,
            prepareToolResultMessage: { result in
                grants.validated(result, revision: HistoryCapture.agentQueryRevision)
            },
            finishTurn: { turn, _ in
                guard turn.toolResults.count == 1, terminalBox.currentSummary != nil else {
                    terminalBox.clearSummary()
                    return nil
                }
                return .end
            },
            prepareRequest: { request, _ in
                let revision = HistoryCapture.agentQueryRevision
                let currentPolicy = policy.current()
                let tools = Self.availableTools(variants, allowed: revision != nil,
                                                includeMemoryAttribution: currentPolicy.memoryAttribution,
                                                includeCountedScroll: currentPolicy.countedScroll,
                                                includeCountedScrollReply: currentPolicy.countedScrollReply,
                                                includeAskUser: currentPolicy.askUser,
                                                resultCardMode: currentPolicy.resultCardMode) + shelf.tools
                var context = request.context
                context.tools = tools
                context.messages = context.messages.map { message in
                    guard case .toolResult(let result) = message else { return message }
                    return .toolResult(grants.validated(result, revision: revision))
                }
                if let index = context.messages.indices.first, case .system(var system) = context.messages[index],
                   case .text(let text) = system.content {
                    system.content = .text(Harness.historyInstructions(text, allowed: revision != nil))
                    context.messages[index] = .system(system)
                }
                let changes = getToolStateChanges(getCurrentTools(context.messages), tools.map(\.aiTool))
                if !changes.toolsAdded.isEmpty || !changes.toolsRemoved.isEmpty {
                    context.messages.append(.system(SystemMessage(
                        content: .text(""),
                        toolsAdded: changes.toolsAdded.isEmpty ? nil : changes.toolsAdded,
                        toolsRemoved: changes.toolsRemoved.isEmpty ? nil : changes.toolsRemoved
                    )))
                }
                return AgentRequestUpdate(context: context)
            }
        ))
    }

    /// Widens the active task's result-card schema when a card-capable app is launched or read.
    func observeApp(_ bundleID: String) {
        toolPolicy.observeApp(bundleID)
    }

    /// Withdraws questions for the rest of the current task after repeated credential requests.
    func disableAskUser() {
        toolPolicy.disableAskUser()
    }

    /// The owner's message (with the JPEGs of its photos and PDFs) under this task's instructions, then
    /// pi's loop until the model answers without tools, `stop()`, a repeated call or pair on the same
    /// screen, or `maxTurns` model turns (a ceiling for a model that runs away). Owner waits reset the
    /// stall history. `includeAskUser` controls whether this task offers ask_user (omitted for Voice
    /// dictation and outside-agent tasks). `onText` gets each finished text block.
    func run(_ text: String, images: [Data] = [], instructions: String, maxTurns: Int,
             includeMemoryAttribution: Bool = true,
             includeCountedScroll: Bool = true,
             includeCountedScrollReply: Bool = true,
             includeAskUser: Bool = false,
             rendersCards: Bool = true,
             resultCardMode: Harness.ResultCardMode = .all,
             timing: ChatStepTiming? = nil,
             terminalSummaryForTool: (@MainActor (ToolCall, PokiCore.ToolAnswer) -> String?)? = nil,
             onText: @escaping @MainActor (String) -> Void) async -> Outcome {
        gate.reset()
        stall.reset()
        terminalBox.reset(evaluator: terminalSummaryForTool)
        defer { terminalBox.reset(evaluator: nil) }
        toolPolicy.set(includeMemoryAttribution: includeMemoryAttribution,
                       includeCountedScroll: includeCountedScroll,
                       includeCountedScrollReply: includeCountedScrollReply,
                       includeAskUser: includeAskUser,
                       rendersCards: rendersCards,
                       resultCardMode: resultCardMode)
        agent.tools = Self.availableTools(toolVariants, allowed: HistoryCapture.agentQueryAllowed,
                                          includeMemoryAttribution: includeMemoryAttribution,
                                          includeCountedScroll: includeCountedScroll,
                                          includeCountedScrollReply: includeCountedScrollReply,
                                          includeAskUser: includeAskUser,
                                          resultCardMode: resultCardMode) + shelf.tools
        use(instructions)
        let turns = Counter()
        let failure = Box()
        let agent = self.agent
        let gate = self.gate
        let unsubscribe = agent.subscribe { event, _ in
            switch event {
            case .turnStart:
                timing?.beginTurn()
                if turns.increment() > maxTurns { gate.end(.overTurns) }
                if gate.stopped { agent.abort() }
            case .messageUpdate(_, let event):
                switch event {
                case .textDelta(_, let delta, _) where !delta.isEmpty: timing?.firstOutput(.text)
                case .thinkingDelta(_, let delta, _) where !delta.isEmpty: timing?.firstOutput(.reasoning)
                case .toolCallStart: timing?.firstOutput(.tool)
                default: break
                }
            case .messageEnd(.assistant(let reply)):
                if reply.stopReason == .error { failure.set(reply.errorMessage ?? "") }
                let texts = reply.content.compactMap { block -> String? in
                    guard case .text(let content) = block else { return nil }
                    let text = content.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : text
                }
                if !texts.isEmpty { timing?.firstOutput(.text, boundary: "message_end") }
                timing?.record("model_complete", "stop=\(reply.stopReason.rawValue)")
                if !texts.isEmpty { await MainActor.run { texts.forEach(onText) } }
            default: break
            }
        }
        defer { unsubscribe() }
        do {
            try await ChatStepTiming.$current.withValue(timing) {
                try await agent.prompt(text, images: images.map { ImageContent(data: $0.base64EncodedString(), mimeType: "image/jpeg") })
            }
        } catch {
            failure.set(error.localizedDescription)
        }
        if gate.stopped {
            switch gate.ending {
            case .waitingForReply: return .waitingForReply
            case .authorizationDeclined: return .authorizationDeclined
            case .manualUnlockRequired: return .manualUnlockRequired
            case .overTurns: return .overTurns
            case .stuck: return .stuck
            default: return .stopped
            }
        }
        if let message = failure.value {
            diagnosticClientBox.current?.recordFallbackModelError(message)
            let seen = endpoint?.seen
            if let seen {
                let key = provider == .custom ? CustomProviders.provider(piProvider: model.provider).flatMap { CustomProviders.key($0.id) } : ModelKeys.key(provider)
                AppLog.shared.add("model", seen.summary(key: key) + ", failed: " + CustomEndpointClient.redacted(message, key: key))
            }
            // The owner's message goes again with the next one, as with the direct clients.
            _ = agent.dropTrailingErroredAssistant()
            return .failed(seen?.transportIssue?.words ?? Self.words(message, provider: provider))
        }
        if let summary = terminalBox.currentSummary {
            appendSummary(summary)
            onText(summary)
        }
        return .done
    }

    func recordLocalReply(to request: String, reply: String) {
        agent.messages.append(.user(UserMessage(content: .text(request))))
        appendSummary(reply)
    }

    private func appendSummary(_ summary: String) {
        let synthetic = AssistantMessage(
            content: [.text(TextContent(text: summary))],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: .stop
        )
        agent.messages.append(.assistant(synthetic))
    }

    /// Ends the task after the step under way: nothing more is sent to the phone or the model.
    func stop() {
        gate.end(.stopped)
        agent.abort()
    }

    /// The leading system message holds the instructions and declares the tools. pi keeps it when a loop
    /// carries messages over, so each task puts its own text in it and leaves the tools as they are.
    private func use(_ instructions: String) {
        var messages = agent.messages
        if case .system(var system)? = messages.first {
            system.content = .text(instructions)
            messages[0] = .system(system)
        } else if let system = createInitialSystemMessage(instructions, nil) {
            messages.insert(.system(system), at: 0)
        }
        agent.messages = messages
    }

    /// The last request boundary: credentials may refresh after prepareRequest, so a switch turned off
    /// meanwhile still takes personal_context out of what the model is told.
    nonisolated static func withoutRevokedPersonalContext(_ messages: [PiSwiftAI.Message], offered: Bool) -> [PiSwiftAI.Message] {
        guard !offered, getCurrentTools(messages).contains(where: { $0.name == SensesContext.name }) else { return messages }
        return messages + [.system(SystemMessage(content: .text(""), toolsRemoved: [ToolReference(name: SensesContext.name)]))]
    }

    private nonisolated static func availableTools(_ variants: [ToolVariant], allowed: Bool,
                                                   includeMemoryAttribution: Bool,
                                                   includeCountedScroll: Bool,
                                                   includeCountedScrollReply: Bool,
                                                   includeAskUser: Bool,
                                                   resultCardMode: Harness.ResultCardMode) -> [AgentTool] {
        variants.compactMap { variant in
            let tool: AgentTool
            switch variant {
            case .standard(let withMemory, let withoutMemory):
                tool = includeMemoryAttribution ? withMemory : withoutMemory
            case .finish(let cache):
                tool = cache.tool(resultCardMode: resultCardMode)
            }
            if tool.name == "screen_history", !allowed { return nil }
            if tool.name == SensesContext.name, !SensesContext.offeredNow { return nil }
            if tool.name == "get_screenshot", resultCardMode == .none { return nil }
            if tool.name == "count_messages", !includeCountedScroll { return nil }
            if tool.name == Harness.countedScrollReplyTool, !(includeCountedScroll && includeCountedScrollReply) { return nil }
            if tool.name == Harness.askUser.name, !includeAskUser { return nil }
            return tool
        }
    }

    private nonisolated static func result(_ answer: PokiCore.ToolAnswer) -> AgentToolResult {
        var content: [ContentBlock] = [.text(TextContent(text: answer.text))]
        if let jpeg = answer.jpeg { content.append(.image(ImageContent(data: jpeg.base64EncodedString(), mimeType: "image/jpeg"))) }
        return AgentToolResult(content: content, isError: answer.isError)
    }

    /// The provider's message for the owner. ChatGPT errors can contain the upstream response body.
    private static func words(_ message: String, provider: ModelProvider) -> String {
        if provider.signsIn {
            if ConnectionCheck.statusIn(message) == 401 || message.contains(ChatGPTAccount.signInAgain) {
                return ChatGPTAccount.signInAgain
            }
            if let status = ConnectionCheck.statusIn(message) {
                let summary = ChatGPTAccount.HTTPFailure(statusCode: status).localizedDescription
                return AppLocalization.text(LocalizedStringResource("\(provider.name), \(summary)"))
            }
            if let match = message.firstMatch(of: #/\(URLError (-\d+)\)/#), let code = Int(match.1) {
                let summary = ChatGPTAccount.NetworkFailure(code: code).localizedDescription
                return AppLocalization.text(LocalizedStringResource("\(provider.name), \(summary)"))
            }
            return AppLocalization.text(LocalizedStringResource("\(provider.name), \(AppLocalization.text("the request failed."))"))
        }
        if message.contains("No API key") || message.contains("missingApiKey") || message.isEmpty && !ModelKeys.hasKey(provider) {
            return AppLocalization.text(LocalizedStringResource("Add your \(provider.name) key. Open Settings, then Models."))
        }
        // The provider's stream ended on an error event with nothing in it (the library prints the
        // missing fields as "undefined"): said plainly, with what is left of it when there is any.
        if message.contains("Error Code undefined") || message.hasSuffix(": undefined") {
            let rest = message.replacingOccurrences(of: "Error Code undefined:", with: "").replacingOccurrences(of: "undefined", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " :"))
            let said = AppLocalization.text(LocalizedStringResource("\(provider.name) ended the answer with an error and gave no reason. This is usually brief on their side. Tap Try Again."))
            return rest.isEmpty ? said : said + " (" + rest + ")"
        }
        return AppLocalization.text(LocalizedStringResource("\(provider.name), \(message.isEmpty ? AppLocalization.text("the request failed.") : message)"))
    }
}

/// Associates an actual history result with the grant under which it was requested.
/// Missing grants (including results carried from another loop) are never trusted.
final class HistoryDeliveryGrants: @unchecked Sendable {
    private let lock = NSLock()
    private var revisions: [String: UInt64] = [:]

    func record(_ id: String, revision: UInt64?) {
        lock.withLock { revisions[id] = revision }
    }

    func validated(_ result: ToolResultMessage, revision: UInt64?) -> ToolResultMessage {
        guard result.toolName == "screen_history", !result.isError else { return result }
        let granted = lock.withLock { revisions[result.toolCallId] }
        guard let revision, granted == revision else {
            var safe = result
            safe.content = [.text(TextContent(text: PokiCore.screenHistoryRevokedMessage))]
            safe.details = nil
            safe.isError = true
            return safe
        }
        return result
    }
}

/// The connectors' tools, read by pi's tasks at each request.
private final class ToolShelf: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [AgentTool] = []
    var tools: [AgentTool] {
        get { lock.withLock { list } }
        set { lock.withLock { list = newValue } }
    }
}

/// Set by stop(), the turn limit or the stall watch, read by the tools on pi's tasks.
private final class StopGate: @unchecked Sendable {
    enum Ending { case stopped, waitingForReply, authorizationDeclined, manualUnlockRequired, overTurns, stuck }
    private let lock = NSLock()
    private var first: Ending?
    func reset() { lock.withLock { first = nil } }
    /// The owner's stop wins over the ending that was already there.
    func end(_ ending: Ending) { lock.withLock { if first == nil || ending == .stopped { first = ending } } }
    var stopped: Bool { lock.withLock { first != nil } }
    var ending: Ending? { lock.withLock { first } }
}

private final class StallWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [(call: String, screen: String)] = []
    func reset() { lock.withLock { steps.removeAll() } }
    func record(call: String, screen: String) -> Bool {
        lock.withLock {
            steps.append((call, screen))
            let pairSteps = PiLoop.stallPairs * 2
            let capacity = max(PiLoop.stallSteps, pairSteps)
            if steps.count > capacity { steps.removeFirst(steps.count - capacity) }
            let repeated = steps.suffix(PiLoop.stallSteps)
            if repeated.count == PiLoop.stallSteps,
               repeated.allSatisfy({ $0.call == call && $0.screen == screen }) { return true }
            let alternating = steps.suffix(pairSteps)
            return alternating.count == pairSteps && alternating.allSatisfy { $0.screen == screen }
                && zip(alternating.dropFirst(2), alternating).allSatisfy { $0.0.call == $0.1.call }
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() -> Int { lock.withLock { n += 1; return n } }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    func set(_ value: String) { lock.withLock { if text == nil { text = value } } }
    var value: String? { lock.withLock { text } }
}

private final class DiagnosticClientBox: @unchecked Sendable {
    private let lock = NSLock()
    private var client: LocalModelDiagnosticHTTPClient?
    func set(_ value: LocalModelDiagnosticHTTPClient) { lock.withLock { client = value } }
    var current: LocalModelDiagnosticHTTPClient? { lock.withLock { client } }
}

private final class TerminalShortCircuitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var evaluator: (@MainActor (ToolCall, PokiCore.ToolAnswer) -> String?)?
    private var summary: String?

    func reset(evaluator: (@MainActor (ToolCall, PokiCore.ToolAnswer) -> String?)?) {
        lock.withLock {
            self.evaluator = evaluator
            self.summary = nil
        }
    }

    var currentEvaluator: (@MainActor (ToolCall, PokiCore.ToolAnswer) -> String?)? {
        lock.withLock { evaluator }
    }

    func record(summary: String) {
        lock.withLock { self.summary = summary }
    }

    func clearSummary() {
        lock.withLock { self.summary = nil }
    }

    var currentSummary: String? {
        lock.withLock { summary }
    }
}
