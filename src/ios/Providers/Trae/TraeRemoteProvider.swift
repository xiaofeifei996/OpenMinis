import Foundation

/// Disabled compatibility transport. Auto requests fail locally before auth or
/// network; creating and then deleting a Remote task cannot prevent syncing.
///
/// The agent loop uses `TraeRemoteAgentProvider`; this exists because Quick
/// Test, title generation and other one-shot paths ask for an `LLMProvider`.
/// Both speak `POST /chat_sessions` + `GET .../events`, so a green Quick Test
/// means the same transport the chat uses is reachable.
final class TraeRemoteProvider: LLMProvider {
    private let instanceId: String
    private let origin: String
    private let expectedSite: TraeAPI.Site?
    private let isInternational: Bool
    private let language: String
    private let region: String
    var model: LLMModel

    var name: String { "Trae Remote" }

    init(instance: ProviderInstance, model: LLMModel, origin: String) {
        self.instanceId = instance.id
        self.origin = origin
        self.model = model
        self.isInternational = instance.providerType == .traeInternational
        self.expectedSite = isInternational ? .international : .china
        self.language = isInternational ? "en-US" : "zh-CN"
        self.region = isInternational ? "US" : "CN"
    }

    private func baseHeaders(token: String) -> [String: String] {
        let webOrigin = isInternational ? "https://solo.trae.ai" : "https://solo.trae.cn"
        return TraeRemoteWire.headers(
            token: token, language: language, region: region, origin: webOrigin)
    }

    func sendMessage(
        messages: [LLMMessage],
        systemPrompt: String?,
        maxTokens: Int,
        temperature: Double?
    ) async throws -> LLMResponse {
        var text = ""
        var usage: LLMUsage?
        var reason: String?
        for try await chunk in try await streamMessage(
            messages: messages, systemPrompt: systemPrompt,
            maxTokens: maxTokens, temperature: temperature
        ) {
            switch chunk {
            case .text(let delta): text += delta
            case .usage(let value): usage = value
            case .finished(let stop): reason = stop
            case .started: break
            }
        }
        return LLMResponse(text: text, stopReason: reason, usage: usage)
    }

    func streamMessage(
        messages: [LLMMessage],
        systemPrompt: String?,
        maxTokens: Int,
        temperature: Double?
    ) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        guard TraeRemoteWire.sessionsEnabled else {
            throw LLMError.providerError(
                message: TraeRemoteWire.unavailableMessage(isInternational: isInternational))
        }
        let token = try await TraeAccountManager.shared.validAccessToken(
            instanceId: instanceId, expectedSite: expectedSite)

        var history: [(role: String, text: String)] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            history.append(("system", systemPrompt))
        }
        for message in messages {
            history.append((message.role.rawValue, message.content))
        }
        let turn = TraeRemoteWire.turn(
            model: model.id, query: TraeRemoteWire.flattenQuery(history))
        guard let createURL = TraeRemoteWire.sessionURL(origin: origin) else {
            throw LLMError.providerError(message: "Trae remote endpoint is invalid.")
        }
        var request = URLRequest(url: createURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        for (key, value) in baseHeaders(token: token) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: TraeRemoteWire.createBody(turn: turn), options: [])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.networkError(underlying: URLError(.badServerResponse))
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.providerError(
                message: TraeRemoteWire.describeCreateFailure(
                    status: http.statusCode, body: data))
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.decodingError(underlying: URLError(.cannotParseResponse))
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

        return AsyncThrowingStream<LLMStreamChunk, Error> { continuation in
            let task = Task {
                var parser = TraeRemoteWire.Parser()
                do {
                    continuation.yield(.started)
                    guard let url = TraeRemoteWire.eventsURL(
                        origin: origin, sessionId: sessionId, messageId: messageId) else {
                        throw LLMError.providerError(
                            message: "Trae remote endpoint is invalid.")
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = "GET"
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
                            try Self.yield(event, to: continuation)
                        }
                        if Task.isCancelled { break }
                    }
                    for event in parser.finish() {
                        try Self.yield(event, to: continuation)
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

    /// Same cleanup as the chat transport: a Quick Test also creates a real
    /// session on the account, so drop it once the reply is complete.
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
        _ = try? await URLSession.shared.data(for: request)
    }

    private static func yield(
        _ event: TraeRemoteWire.Event,
        to continuation: AsyncThrowingStream<LLMStreamChunk, Error>.Continuation
    ) throws {
        switch event {
        case .text(let text): continuation.yield(.text(text))
        case .reasoning: break
        case .toolCall: break
        case .usage(let input, let output):
            continuation.yield(.usage(LLMUsage(
                inputTokens: input, outputTokens: output,
                cacheCreationInputTokens: nil, cacheReadInputTokens: nil)))
        case .done(let reason): continuation.yield(.finished(stopReason: reason))
        case .failed(let message): throw LLMError.providerError(message: message)
        }
    }
}

/// Which Trae transport a model must use.
///
/// Auto goes to the Remote session wire because the IDE wire cannot serve it
/// (measured: `3003` / `high + disabled`, unchanged by effort or version
/// fields). A named model keeps the IDE wire, which is verified per function
/// and carries native `tool_calls`.
enum TraeRoute {
    static func usesRemoteSession(modelId: String) -> Bool {
        TraeAPI.isAuto(modelId)
    }
}
