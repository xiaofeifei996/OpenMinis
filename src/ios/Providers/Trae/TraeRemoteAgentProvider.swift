import Foundation
import os.log

private let remoteLogger = AppLogger(category: "TraeRemoteAgent")

/// Disabled compatibility transport. Auto requests fail locally before auth or
/// network because Remote tasks are visible in the official app. The protocol
/// below is retained only for offline research, not as an active Auto route.
///
/// The IDE wire (`llm_utils_chat` + `inline_chat`) cannot serve Auto: the gate
/// pairs a fixed `high` reasoning effort with a roster entry that declares
/// `support_thinking: false` and answers `3003` before the model runs. This
/// transport uses the route the vendor's own client uses for Auto — create a
/// Remote session, read its events — and keeps the local tools owned here.
///
/// The Remote agent runs its own sandbox tools. Those are never surfaced to the
/// local loop (they would execute inside Trae's sandbox, not on the device);
/// the local tool catalog is described in the system prompt and requested with
/// a text block, which `TraeRemoteWire.Parser` turns back into real calls.
final class TraeRemoteAgentProvider: AgentProvider {
    private let instanceId: String
    private let origin: String
    private let expectedSite: TraeAPI.Site?
    private let isInternational: Bool
    private let modelId: String
    private let language: String
    private let region: String
    let model: LLMModel

    var name: String { "Trae Remote" }
    var defaultMaxTokens: Int { 16_384 }

    init(instance: ProviderInstance, model: LLMModel, origin: String) {
        self.instanceId = instance.id
        self.origin = origin
        self.modelId = model.id
        self.model = model
        self.isInternational = instance.providerType == .traeInternational
        self.expectedSite = isInternational ? .international : .china
        self.language = isInternational ? "en-US" : "zh-CN"
        self.region = isInternational ? "US" : "CN"
    }

    // MARK: - Transport

    private func baseHeaders(token: String) -> [String: String] {
        let webOrigin = isInternational ? "https://solo.trae.ai" : "https://solo.trae.cn"
        return TraeRemoteWire.headers(
            token: token,
            language: language,
            region: region,
            origin: webOrigin
        )
    }

    /// One create attempt. Returns the body even on a non-2xx answer so the
    /// caller can read a bounded business code out of it.
    private static func sendCreate(
        _ request: URLRequest
    ) async throws -> (Data, HTTPURLResponse?) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, response as? HTTPURLResponse)
    }

    func streamAgentMessageClamped(
        messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        maxTokens: Int,
        thinkingLevel: ThinkingLevel
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        guard TraeRemoteWire.sessionsEnabled else {
            throw LLMError.providerError(
                message: TraeRemoteWire.unavailableMessage(isInternational: isInternational))
        }
        let token = try await TraeAccountManager.shared.validAccessToken(
            instanceId: instanceId, expectedSite: expectedSite)

        let history = Self.flatten(messages, systemPrompt: systemPrompt, tools: tools)
        let query = TraeRemoteWire.flattenQuery(history)
        let turn = TraeRemoteWire.turn(model: modelId, query: query)
        let body = TraeRemoteWire.createBody(turn: turn)
        guard let createURL = TraeRemoteWire.sessionURL(origin: origin) else {
            throw LLMError.providerError(message: "Trae remote endpoint is invalid.")
        }

        var request = URLRequest(url: createURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        for (key, value) in baseHeaders(token: token) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])

        var createData: Data
        var createHTTP: HTTPURLResponse?
        (createData, createHTTP) = try await Self.sendCreate(request)

        // No retry. A 409/991210 here means "operation_in_progress": the
        // service has already created a session for this account and is still
        // working on it. Repeating the create only adds another stuck row,
        // which is what kept the conflict alive in the first place.
        let data = createData
        guard let http = createHTTP else {
            throw LLMError.networkError(underlying: URLError(.badServerResponse))
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.providerError(
                message: TraeRemoteWire.describeCreateFailure(
                    status: http.statusCode, body: data))
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.decodingError(
                underlying: URLError(.cannotParseResponse))
        }
        if let code = (root["code"] as? NSNumber)?.intValue, code != 0 {
            throw LLMError.providerError(message: TraeRemoteError.describe(root))
        }
        let payload = root["data"] as? [String: Any] ?? root
        guard let sessionId = payload["chat_session_id"] as? String, !sessionId.isEmpty,
              let messageId = payload["message_id"] as? String, !messageId.isEmpty else {
            throw LLMError.providerError(
                message: "Trae's remote session did not return a session id.")
        }

        remoteLogger.info("Trae remote session started (auto=\(turn.strategy == "auto"))")
        return events(
            token: token,
            sessionId: sessionId,
            messageId: messageId,
            isAuto: turn.strategy == "auto"
        )
    }

    /// Drop the Remote session once its reply is done. Minis keeps its own
    /// transcript, so the account-side copy only duplicates history in the
    /// vendor's app and triggers its task notifications. Best effort: a failed
    /// delete must never turn a good reply into an error.
    private func discardSession(token: String, sessionId: String) async {
        guard let url = TraeRemoteWire.deleteURL(origin: origin, sessionId: sessionId)
        else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 20
        for (key, value) in baseHeaders(token: token) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["env": "remote"], options: [])
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                remoteLogger.info("Trae remote session cleanup returned \(http.statusCode)")
            }
        } catch {
            remoteLogger.info("Trae remote session cleanup failed")
        }
    }

    private func events(
        token: String,
        sessionId: String,
        messageId: String,
        isAuto: Bool
    ) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        AsyncThrowingStream<AgentStreamEvent, Error> { continuation in
            let task = Task {
                var parser = TraeRemoteWire.Parser()
                var emittedTextStart = false
                var calledTools = false
                do {
                    guard let url = TraeRemoteWire.eventsURL(
                        origin: origin, sessionId: sessionId, messageId: messageId) else {
                        throw LLMError.providerError(message: "Trae remote endpoint is invalid.")
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = "GET"
                    // The agent can spend a while in its own sandbox before
                    // the first token; the stream itself is bounded by the
                    // caller's idle watchdog.
                    request.timeoutInterval = 900
                    for (key, value) in TraeRemoteWire.streamHeaders(baseHeaders(token: token)) {
                        request.setValue(value, forHTTPHeaderField: key)
                    }

                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw LLMError.networkError(underlying: URLError(.badServerResponse))
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        throw LLMError.providerError(
                            message: TraeRemoteWire.describeHTTPFailure(
                                status: http.statusCode, stage: .readEvents))
                    }

                    for try await line in bytes.lines {
                        for event in parser.consume(line) {
                            try Self.apply(
                                event,
                                continuation: continuation,
                                emittedTextStart: &emittedTextStart,
                                calledTools: &calledTools
                            )
                        }
                        if Task.isCancelled { break }
                    }
                    for event in parser.finish() {
                        try Self.apply(
                            event,
                            continuation: continuation,
                            emittedTextStart: &emittedTextStart,
                            calledTools: &calledTools
                        )
                    }
                    continuation.finish()
                    await self.discardSession(token: token, sessionId: sessionId)
                } catch is CancellationError {
                    continuation.finish()
                    await self.discardSession(token: token, sessionId: sessionId)
                } catch {
                    continuation.finish(throwing: error)
                    await self.discardSession(token: token, sessionId: sessionId)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func apply(
        _ event: TraeRemoteWire.Event,
        continuation: AsyncThrowingStream<AgentStreamEvent, Error>.Continuation,
        emittedTextStart: inout Bool,
        calledTools: inout Bool
    ) throws {
        switch event {
        case .text(let text):
            if !emittedTextStart {
                continuation.yield(.contentBlockStart(.text))
                emittedTextStart = true
            }
            continuation.yield(.textDelta(text))
        case .reasoning(let text):
            continuation.yield(.thinkingDelta(text))
        case .toolCall(let name, let arguments):
            calledTools = true
            emittedTextStart = false
            let id = UUID().uuidString
            let args = TraeRemoteWire.decodeObject(arguments) ?? [:]
            continuation.yield(.contentBlockStart(.toolUse(id: id, name: name)))
            continuation.yield(.toolCallComplete(id: id, name: name, args: args, metadata: nil))
        case .usage(let input, let output):
            continuation.yield(.usage(LLMUsage(
                inputTokens: input, outputTokens: output,
                cacheCreationInputTokens: nil, cacheReadInputTokens: nil)))
        case .done(let reason):
            continuation.yield(.done(stopReason: calledTools ? .toolUse : Self.stopReason(reason)))
        case .failed(let message):
            throw LLMError.providerError(message: message)
        }
    }

    private static func stopReason(_ raw: String?) -> AgentStopReason {
        switch (raw ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
        case "length", "max_tokens": return .maxTokens
        default: return .endTurn
        }
    }

    // MARK: - History flattening

    /// Role-labelled transcript. Tool calls/results are rendered as text
    /// because this wire has no native caller-tool channel.
    static func flatten(
        _ messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition]
    ) -> [(role: String, text: String)] {
        var out: [(role: String, text: String)] = []
        let instructions = instructions(systemPrompt: systemPrompt, tools: tools)
        if !instructions.isEmpty { out.append((role: "system", text: instructions)) }
        for message in messages {
            var pieces: [String] = []
            for part in message.parts {
                switch part {
                case .text(let value):
                    if !value.isEmpty { pieces.append(value) }
                case .toolUse(_, let name, let input, _):
                    pieces.append("[Client Tool Call: \(name)]\n"
                        + TraeRemoteWire.encode(input, fallback: "{}"))
                case .toolResult(_, let name, let content, let isError, _, _, _, _, _):
                    let status = isError ? "failed" : "succeeded"
                    pieces.append("[Client Tool Result: \(name) status=\(status)]\n" + content)
                case .imageData:
                    pieces.append("[Image attachment omitted on this transport.]")
                }
            }
            let text = pieces.joined(separator: "\n\n")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            out.append((role: message.role == .user ? "user" : "assistant", text: text))
        }
        return out
    }

    /// The tool contract the Remote agent understands: it has no native caller
    /// function channel, so calls arrive as one text block per turn.
    static func instructions(systemPrompt: String?, tools: [AgentToolDefinition]) -> String {
        var lines: [String] = []
        if let systemPrompt, !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(systemPrompt)
        }
        guard !tools.isEmpty else { return lines.joined(separator: "\n\n") }
        lines.append("""
        The client tools below run on the user's device, not in your sandbox. \
        You cannot execute them yourself, and the sandbox tools you do have cannot reach \
        the user's files or device. To use one, reply with exactly one block per call and \
        no prose in that turn:
        <opencode_tool_call>{"name":"tool_name","input":{}}</opencode_tool_call>
        Do not add an id field. Use an exact declared tool name and arguments matching its \
        schema. Wait for the client result before continuing, and never claim a client-side \
        action succeeded unless a later client tool result confirms it.
        """)
        var catalog: [[String: Any]] = []
        for tool in tools {
            var parameters: [String: Any] = ["type": "object", "properties": [String: Any]()]
            var properties: [String: Any] = [:]
            for (name, param) in tool.parameters {
                var schema: [String: Any]
                switch param.type {
                case .string:
                    schema = ["type": "string"]
                    if let values = param.enumValues, !values.isEmpty { schema["enum"] = values }
                case .integer: schema = ["type": "integer"]
                case .boolean: schema = ["type": "boolean"]
                case .array:
                    schema = ["type": "array",
                              "items": (param.schema?.jsonSchema()) ?? ["type": "string"]]
                }
                schema["description"] = param.description
                properties[name] = schema
            }
            parameters["properties"] = properties
            if !tool.required.isEmpty { parameters["required"] = tool.required }
            catalog.append([
                "name": tool.name,
                "description": tool.description,
                "parameters": parameters,
            ])
        }
        lines.append("Available client tools (JSON):")
        lines.append(TraeRemoteWire.encode(catalog, fallback: "[]"))
        return lines.joined(separator: "\n\n")
    }
}
