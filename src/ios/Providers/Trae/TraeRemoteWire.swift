import Foundation

/// Trae's Remote session wire — the route its own web/SOLO client uses.
///
/// Why this exists: `llm_utils_chat` with `function: inline_chat` (no model)
/// answers Auto with `code 3003` / `Invalid combination of reasoning_effort and
/// thinking type: high + disabled`. That is a server-side pairing of a fixed
/// `high` effort with a roster entry that declares `support_thinking: false`,
/// and no request body field can change it — measured with no effort field, an
/// explicit `reasoning_effort: minimal`, and a raised `app_version_code`.
///
/// The vendor's own client does not use that wire for Auto at all. It creates a
/// Remote session and lets the service pick:
///
///   POST /api/remote/v1/chat_sessions
///   GET  /api/remote/v1/chat_sessions/{id}/events?reply_to_message_id={mid}
///
/// with `model_name: ""` and `model_selection_strategy: "auto"`. Verified on a
/// real account: session created (HTTP 200, code 0), events streamed, and the
/// agent's `finish` tool carried the expected answer.
///
/// Delivery constraints this file encodes, all measured or read from the
/// vendor's public bundle:
///   * the Remote gate wants `X-Trae-Client-Type: web` plus a SOLO origin —
///     the IDE-shaped headers answer 403 with an empty body;
///   * `query` is one flattened string, not a message array;
///   * `thought` inside `plan_item` is a CUMULATIVE snapshot, so deltas must be
///     computed rather than concatenated;
///   * the remote agent runs its own sandbox tools, so those must never be
///     reported to the local tool loop as client calls. Only the `finish`
///     tool's summary is an answer.
enum TraeRemoteWire {
    /// Disabled deliberately: Remote creates account-side tasks visible in the
    /// official app. Post-reply deletion is not a no-sync guarantee. Keep the
    /// protocol code for offline research, but reject before tokens or network.
    static let sessionsEnabled = false

    static func unavailableMessage(isInternational: Bool) -> String {
        isInternational
            ? "Trae Auto is disabled to avoid creating tasks in the official app. Please select a specific model."
            : "为避免在官方 App 中创建同步任务，已停用 Trae Auto。请手动选择具体模型。"
    }

    static let basePath = "/api/remote/v1"
    static let sessionsPath = basePath + "/chat_sessions"

    /// Shared by chat and Quick Test. sessionsPath already includes basePath.
    static func sessionURL(origin: String) -> URL? {
        URL(string: sessionRoot(origin) + sessionsPath)
    }

    /// The event feed for one created session. Shares `sessionRoot` with
    /// `sessionURL` so a custom origin with a trailing slash cannot produce a
    /// doubled `//api/remote/v1` the way the old inline concatenation did.
    static func eventsURL(
        origin: String,
        sessionId: String,
        messageId: String
    ) -> URL? {
        guard var components = URLComponents(
            string: sessionRoot(origin) + sessionsPath + "/\(sessionId)/events") else {
            return nil
        }
        components.queryItems = [
            URLQueryItem(name: "reply_to_message_id", value: messageId)
        ]
        return components.url
    }

    private static func sessionRoot(_ origin: String) -> String {
        origin.hasSuffix("/") ? String(origin.dropLast()) : origin
    }

    /// Effort tiers are not sent on this wire: the service chooses per model.
    /// Sending one would repeat the failure this route exists to avoid.

    // MARK: - Identity

    /// The headers the web client sends. Kept separate from
    /// `TraeAPI.clientHeaders()` on purpose: that set is the IDE fingerprint,
    /// and the Remote gate rejects it.
    static func headers(token: String, language: String = "zh-CN", region: String = "CN",
                        origin: String = "https://solo.trae.cn") -> [String: String] {
        let root = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
        return [
            "Authorization": "Cloud-IDE-JWT \(token)",
            "Content-Type": "application/json",
            "X-Trae-Client-Type": "web",
            "X-Preferenced-Language": language,
            "x-user-region": region,
            "Origin": root,
            "Referer": root + "/",
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36",
            "Accept": "application/json",
        ]
    }

    static func streamHeaders(_ base: [String: String]) -> [String: String] {
        var headers = base
        headers["Accept"] = "text/event-stream"
        return headers
    }

    /// `DELETE /chat_sessions/:id`. A Remote turn is a real session on the
    /// account, so it shows up in the vendor's own app and can raise its task
    /// notifications. Deleting it once the reply is complete keeps Minis'
    /// traffic out of that list.
    static func deleteURL(origin: String, sessionId: String) -> URL? {
        guard !sessionId.isEmpty,
              let url = URL(string: sessionRoot(origin) + sessionsPath + "/\(sessionId)")
        else { return nil }
        return url
    }

    // MARK: - Session creation

    /// One Remote turn. `strategy` is `auto` when the model id means "let the
    /// service choose"; a named model sends `manual` plus its own name.
    struct Turn {
        let mode: String
        let strategy: String
        let modelName: String
        let agentType: String
        let query: String
    }

    /// `auto` is the picker row whose id is `auto`/empty. A named model keeps
    /// the existing IDE wire and never reaches here, but the mapping is kept
    /// explicit so no caller can accidentally serialize "auto" as a model.
    static func turn(model: String, query: String) -> Turn {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        let isAuto = trimmed.isEmpty || lowered == "auto"
        return Turn(
            mode: "code",
            strategy: isAuto ? "auto" : "manual",
            // The service ignores this for `auto`; an empty string is what the
            // vendor's own client sends, and it is what keeps the roster
            // decision server-side.
            modelName: isAuto ? "" : trimmed,
            // The vendor's `buildSendMessageRequest` picks `SoloAgent` for a
            // Remote session (`d = l ? Eo.SoloAgent : e.agentType`, where `l`
            // is "remote and not a team session"). `solo_agent_remote` is the
            // agent *directory* id, not the type this endpoint accepts: with
            // it the service creates the session and then fails it, leaving a
            // stuck row that makes every later create answer 409/991210.
            agentType: "solo_agent",
            query: query
        )
    }

    /// The `common_params` blob. Only the fields the vendor sends for a
    /// consumer `code` session; anything account-specific is deliberately
    /// omitted rather than guessed.
    static func commonParams(mode: String, language: String = "zh-cn",
                             appLanguage: String = "zh-CN") -> String {
        let params: [String: Any] = [
            "language": language,
            "app_language": appLanguage,
            "quality": "stable",
            "app_version": "1.0.0.1229",
            "scope": "marscode-cn",
            "tenant": "marscode",
            "region": "cn",
            "aiRegion": "cn",
            "is_privacy_mode": 0,
            "privacy_mode": "off",
            "solo_chat_mode": mode,
        ]
        return encode(params, fallback: "{}")
    }

    /// The whole `POST /chat_sessions` body.
    static func createBody(turn: Turn) -> [String: Any] {
        let initial: [String: Any] = [
            "content": [Any](),
            // The vendor sends `query: JSON.stringify(w)` — a JSON string, not
            // the bare transcript. Sending plain text is rejected downstream.
            "query": encodeJSONString(turn.query),
            "model_name": turn.modelName,
            "agent_type": turn.agentType,
            // No `agent_id`: the vendor omits it for Remote sessions
            // (`...a || l ? {} : { agent_id: e.agentId }`).
            "model_selection_strategy": turn.strategy,
            "common_params": commonParams(mode: turn.mode),
        ]
        return [
            "mode": turn.mode,
            "environment_id": "default",
            "env": "remote",
            "origin": "web",
            "initial_message": initial,
        ]
    }

    /// `JSON.stringify(text)` equivalent. Falls back to an empty JSON string
    /// rather than emitting invalid JSON if serialization ever fails.
    static func encodeJSONString(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(
                withJSONObject: [text], options: []),
              let wrapped = String(data: data, encoding: .utf8),
              wrapped.hasPrefix("["), wrapped.hasSuffix("]") else { return "\"\"" }
        return String(wrapped.dropFirst().dropLast())
    }

    // MARK: - Query flattening

    /// Flatten history into the single `query` string this endpoint expects.
    /// Roles are labelled the way the vendor renders them so the model sees a
    /// transcript rather than one run-on paragraph.
    static func flattenQuery(_ messages: [(role: String, text: String)]) -> String {
        var parts: [String] = []
        for message in messages {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            switch message.role {
            case "system": parts.append("[System]\n" + text)
            case "assistant": parts.append("[Assistant]\n" + text)
            case "tool": parts.append("[Client Tool Result]\n" + text)
            default: parts.append(text)
            }
        }
        let flat = parts.joined(separator: "\n\n")
        return encode([["type": "text", "data": ["content": flat]]], fallback: "[]")
    }

    // MARK: - Events

    /// What one Remote event means to the local agent loop.
    enum Event: Equatable {
        /// Visible answer text that has not been emitted yet.
        case text(String)
        /// Reasoning text that has not been emitted yet.
        case reasoning(String)
        /// A caller tool the model asked for, parsed out of the text.
        case toolCall(name: String, arguments: String)
        case usage(input: Int, output: Int)
        case done(reason: String?)
        case failed(String)
    }

    /// Turns the Remote event stream into deltas.
    ///
    /// Stateful on purpose: `plan_item.thought` is a cumulative snapshot per
    /// plan item, so the same text arrives again in every frame. Emitting each
    /// snapshot verbatim would repeat the answer; emitting only a strict
    /// suffix is what keeps it readable.
    struct Parser {
        private var eventName = ""
        private var dataLines: [String] = []
        private var thought = ""
        private var thoughtReasoning = ""
        private var emittedToolBlocks = Set<String>()
        private var finished = false

        /// Feed one raw SSE line (already split on newlines).
        mutating func consume(_ line: String) -> [Event] {
            if line.hasPrefix("event:") {
                eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                return []
            }
            if line.hasPrefix("id:") { return [] }
            if !line.hasPrefix("data:") {
                if line.isEmpty { return flush() }
                return []
            }
            let after = line.dropFirst(5)
            dataLines.append(after.first == " " ? String(after.dropFirst()) : String(after))
            return []
        }

        /// End of stream with an unterminated frame still pending.
        mutating func finish() -> [Event] {
            var out = flush()
            if !finished {
                finished = true
                out.append(.done(reason: nil))
            }
            return out
        }

        private mutating func flush() -> [Event] {
            let name = eventName
            let payload = dataLines.joined(separator: "\n")
            eventName = ""
            dataLines = []
            guard !payload.isEmpty else { return [] }
            if payload == "[DONE]" {
                finished = true
                return [.done(reason: nil)]
            }
            guard let root = decodeObject(payload) else {
                // An unparsable frame is not a reason to fail the turn.
                return []
            }
            return handle(name: name, root)
        }

        private mutating func handle(name: String, _ root: [String: Any]) -> [Event] {
            switch name {
            case "error":
                return [.failed(TraeRemoteError.describe(root))]
            case "done":
                guard !finished else { return [] }
                finished = true
                return [.done(reason: root["finish_reason"] as? String)]
            case "token_usage", "usage":
                let input = TraeRemoteWire.int(root["prompt_tokens"]) ?? TraeRemoteWire.int(root["input_tokens"]) ?? 0
                let output = TraeRemoteWire.int(root["completion_tokens"]) ?? TraeRemoteWire.int(root["output_tokens"]) ?? 0
                return [.usage(input: input, output: output)]
            case "plan_item":
                return planItem(root["plan_item"] as? [String: Any] ?? root)
            case "output":
                return output(root)
            default:
                return []
            }
        }

        /// A plan item is either narrating (`thought`) or running one of the
        /// remote agent's own tools. Only `finish` is user-visible.
        private mutating func planItem(_ item: [String: Any]) -> [Event] {
            var out: [Event] = []
            let tool = item["tool_call_info"] as? [String: Any]
            let toolName = tool?["name"] as? String
            if toolName == "finish" {
                let params = tool?["params"] as? [String: Any]
                if let summary = params?["summary"] as? String, !summary.isEmpty {
                    out.append(contentsOf: appendText(summary))
                }
                return out
            }
            // Remote sandbox tools are never exposed to the local loop.
            let snapshot = item["thought"] as? String ?? ""
            if !snapshot.isEmpty {
                out.append(contentsOf: appendText(snapshot))
            }
            if let reasoning = item["reasoning_content"] as? String, !reasoning.isEmpty {
                out.append(contentsOf: appendReasoning(reasoning))
            }
            return out
        }

        /// The IDE-shaped `output` frame, in case a gateway emits it here too.
        private mutating func output(_ root: [String: Any]) -> [Event] {
            var out: [Event] = []
            if let reasoning = root["reasoning_content"] as? String, !reasoning.isEmpty {
                out.append(contentsOf: appendReasoning(reasoning))
            }
            if let text = root["response"] as? String, !text.isEmpty {
                out.append(contentsOf: appendText(text))
            }
            return out
        }

        private mutating func appendReasoning(_ snapshot: String) -> [Event] {
            let delta = Self.delta(snapshot, after: thoughtReasoning)
            guard !delta.isEmpty else { return [] }
            thoughtReasoning = snapshot
            return [.reasoning(delta)]
        }

        private mutating func appendText(_ snapshot: String) -> [Event] {
            let delta = Self.delta(snapshot, after: thought)
            guard !delta.isEmpty else { return [] }
            thought = snapshot
            return Self.splitToolBlocks(delta, seen: &emittedToolBlocks)
        }

        /// Suffix of `snapshot` that has not been emitted. A snapshot that is
        /// not an extension of what came before (the service reworded mid
        /// stream) yields nothing rather than garbled duplication; the next
        /// extension resumes normally.
        static func delta(_ snapshot: String, after previous: String) -> String {
            if snapshot.hasPrefix(previous) { return String(snapshot.dropFirst(previous.count)) }
            if previous.hasPrefix(snapshot) { return "" }
            if snapshot == previous { return "" }
            // Divergent rewrite: emit the part beyond the shared prefix.
            var index = snapshot.startIndex
            var other = previous.startIndex
            while index < snapshot.endIndex, other < previous.endIndex,
                  snapshot[index] == previous[other] {
                index = snapshot.index(after: index)
                other = previous.index(after: other)
            }
            let remainder = String(snapshot[index...])
            return remainder.isEmpty ? "" : remainder
        }

        /// The Remote agent has no native caller-tool channel, so the local
        /// loop's tools are described in the prompt and requested with a text
        /// block. Any such block is removed from the visible answer.
        static func splitToolBlocks(_ text: String, seen: inout Set<String>) -> [Event] {
            let open = "<opencode_tool_call>"
            let close = "</opencode_tool_call>"
            var out: [Event] = []
            var visible = ""
            var rest = text
            while let start = rest.range(of: open) {
                visible += String(rest[rest.startIndex..<start.lowerBound])
                let tail = rest[start.upperBound...]
                guard let end = tail.range(of: close) else {
                    // Incomplete block: keep it out of the answer; the next
                    // snapshot will complete it.
                    rest = ""
                    break
                }
                let body = String(tail[tail.startIndex..<end.lowerBound])
                rest = String(tail[end.upperBound...])
                if seen.contains(body) { continue }
                seen.insert(body)
                if let object = decodeObject(body),
                   let name = object["name"] as? String, !name.isEmpty {
                    let arguments: [String: Any] = object["input"] as? [String: Any] ?? [:]
                    out.append(.toolCall(name: name, arguments: encode(arguments, fallback: "{}")))
                }
            }
            visible += rest
            if !visible.isEmpty { out.insert(.text(visible), at: 0) }
            return out
        }
    }

    // MARK: - Helpers

    static func encode(_ object: Any, fallback: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return fallback }
        return text
    }

    static func decodeObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    // MARK: - Transport failures

    /// Which request failed. Both requests used to answer with one identical
    /// sentence, so a 409 could not be told apart from a failed create.
    enum Stage: String {
        case createSession = "while creating the session"
        case readEvents = "while reading the reply stream"
    }

    /// Fixed text only: the upstream body is never echoed. The stage suffix is
    /// what makes a create failure distinguishable from an events failure.
    static func describeHTTPFailure(status: Int, stage: Stage) -> String {
        let reason: String
        switch status {
        case 401: reason = "Trae authentication was rejected. Please check the saved sign-in."
        case 403: reason = "Trae denied access to this request. Check account permissions."
        case 409: reason = "Trae rejected this request as a conflict (HTTP 409)."
        case 429: reason = "Trae rate limit reached. Please wait before trying again."
        case 500...599: reason = "Trae's remote session service is unavailable (HTTP \(status))."
        default: reason = "Trae's remote session request failed (HTTP \(status))."
        }
        return reason + " Failed " + stage.rawValue + "."
    }

    /// A failed create can carry a business code in its JSON body (the service
    /// answers 409 for more than one conflict). `TraeRemoteError.describe`
    /// already reduces a body to a bounded numeric code plus fixed prose, so
    /// reuse it instead of losing the reason — the text of the body stays out.
    static func describeCreateFailure(status: Int, body: Data) -> String {
        let base = describeHTTPFailure(status: status, stage: .createSession)
        let codes = businessCodes(in: body)
        guard !codes.isEmpty else { return base }
        if codes.contains("business code \(transientConflictCode)") {
            return "Trae is still working on an earlier session for this account "
                + "(business code \(transientConflictCode)). Wait a moment, then send again. "
                + "Failed " + Stage.createSession.rawValue + "."
        }
        return base + " (" + codes.joined(separator: ", ") + ")"
    }

    /// `991210` answers `operation_in_progress`: the account already has a
    /// session the service is still working on. It is not a rejected
    /// parameter, and repeating the create only adds another stuck session.
    static let transientConflictCode = 991_210

    /// Bounded numeric business codes only. Top level or a nested `error`
    /// object; anything out of range or non-numeric is dropped, and the body
    /// text never reaches the caller.
    static func businessCodes(in body: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return [] }
        var candidates: [Any?] = [root["code"], root["error_code"]]
        if let error = root["error"] as? [String: Any] {
            candidates.append(error["code"])
            candidates.append(error["error_code"])
        }
        var codes: [String] = []
        for candidate in candidates {
            guard let code = (candidate as? NSNumber)?.intValue else { continue }
            guard (1...999_999).contains(code) else { continue }
            let text = "business code \(code)"
            if !codes.contains(text) { codes.append(text) }
        }
        return codes
    }

    /// True when a failed create should be attempted once more, the way the
    /// vendor retries its own send after this code. Only an explicit 409 with
    /// that code qualifies; everything else fails immediately.
    static func isTransientCreateConflict(status: Int, body: Data) -> Bool {
        guard status == 409 else { return false }
        return businessCodes(in: body).contains("business code \(transientConflictCode)")
    }
}

/// Remote failures, classified without echoing the upstream body. The body can
/// carry request ids, account identifiers and prompts, so it never reaches the
/// UI; only a bounded numeric code and a fixed description do.
enum TraeRemoteError {
    static func describe(_ root: [String: Any]) -> String {
        var statuses: [Int] = []
        func inspect(_ value: Any, depth: Int) {
            guard depth < 4 else { return }
            if let object = value as? [String: Any] {
                for (key, child) in object {
                    let lowered = key.lowercased()
                    if lowered == "status", let number = child as? Int, (100...599).contains(number) {
                        statuses.append(number)
                    }
                    if ["error", "message", "detail", "code", "status_code"].contains(lowered) {
                        inspect(child, depth: depth + 1)
                    }
                }
            }
        }
        inspect(root, depth: 0)
        let code = (root["code"] as? NSNumber)?.intValue
        let description: String
        if code == 401 || statuses.contains(401) {
            description = "Trae authentication was rejected. Please check the saved sign-in."
        } else if code == 403 || statuses.contains(403) {
            description = "Trae denied access to this request. Check account permissions."
        } else if code == 429 || statuses.contains(429) {
            description = "Trae rate limit reached. Please wait before trying again."
        } else if code == 400 || statuses.contains(400) {
            description = "Trae rejected the request parameters."
        } else {
            description = "Trae's remote session failed before it produced an answer."
        }
        var codes: [String] = []
        if let code, (0...999_999).contains(code) { codes.append("code \(code)") }
        if let status = statuses.first(where: { $0 != 200 }) { codes.append("HTTP \(status)") }
        return codes.isEmpty ? description : description + " (" + codes.joined(separator: ", ") + ")"
    }
}
