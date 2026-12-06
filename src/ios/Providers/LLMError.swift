import Foundation

/// Local final-dispatch guard. Not a provider rejection and never retried.
struct ModelTurnPreflightError: LocalizedError {
    let count: Int
    var errorDescription: String? {
        "The request contains \(count) model history entries (automatic compaction threshold: 95). Compact the conversation before resuming. No request was sent."
    }
}

enum LLMError: LocalizedError {
    case invalidAPIKey(detail: String = "")
    case networkError(underlying: Error)
    case providerError(message: String)
    /// Transient server-side errors (HTTP 500/502/503/504/529) that should be
    /// retried on the same model rather than triggering a group fallback.
    ///
    /// [T-fallback-503-budget] `statusCode` is the HTTP status the mapping site
    /// actually saw, and is nil for transient conditions with no HTTP response
    /// of their own (stall/TTFB timeouts, empty responses, compaction breaches).
    /// It exists so the fallback planner can tell "the upstream answered 503,
    /// this model has no capacity" from "our link/stream misbehaved" WITHOUT
    /// substring-matching a body that may legitimately contain "503".
    case transientError(message: String, statusCode: Int? = nil)
    case decodingError(underlying: Error)
    case rateLimited
    /// Raccoon HTTP 429 diagnostics retain only a bounded integer business code.
    case raccoonRateLimited(code: Int?)
    /// [T-raccoon-risk-control] The upstream has flagged the whole ACCOUNT, not
    /// throttled one model. Raccoon answers HTTP 429 with business code `200108`
    /// or `200109` and the text "检测到异常调用或非官方客户端访问，账号已临时限制
    /// 使用，限制将在几小时后自动解除，期间不支持提前恢复" — a multi-hour
    /// account-level restriction.
    ///
    /// It is deliberately NOT `.rateLimited` and NOT `.raccoonRateLimited`:
    ///   * `.rateLimited` is retried/fallen back, and every retry while the
    ///     account is flagged is itself a new "异常调用" — the ban is extended;
    ///   * a group fallback would move to a sibling model on the SAME account,
    ///     which the upstream judges identically.
    /// So this case is neither retryable nor fallbackable, and it carries the
    /// remaining cooldown so the UI can say how long to wait.
    case accountRestricted(code: Int?, retryAfter: TimeInterval?)
    case cancelled
    case unknown(underlying: Error?)

    var errorDescription: String? {
        switch self {
        case .invalidAPIKey(let detail):
            return detail.isEmpty ? "Invalid API key" : "Invalid API key: \(detail)"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .providerError(let message):
            return "Provider error: \(message)"
        case .transientError(let message, _):
            return "Service temporarily unavailable: \(message)"
        case .decodingError(let error):
            return "Decoding error: \(error.localizedDescription)"
        case .rateLimited:
            return "Rate limited — please try again later"
        case .raccoonRateLimited(let code):
            return "Raccoon rate limited code=\(code.map { String($0) } ?? "unknown")"
        case .accountRestricted(let code, let retryAfter):
            // Bounded, no body echo. The upstream's own wording is a multi-hour
            // ban that cannot be lifted early, so say that instead of "try again".
            let hours = retryAfter.map { max(1, Int(($0 / 3600).rounded(.up))) }
            let window = hours.map { " · \($0)h" } ?? ""
            let suffix = code.map { " [\($0)]" } ?? ""
            return "Account temporarily restricted by the provider — non-official client traffic was detected. It lifts on its own after a few hours and cannot be lifted early\(window)\(suffix)."
        case .cancelled:
            return "Request was cancelled"
        case .unknown(let error):
            return "Unknown error: \(error?.localizedDescription ?? "no details")"
        }
    }

    /// Kept here so standalone LLMError extraction remains Foundation-only.
    /// HTTP requires 400 + a known 100-turn diagnostic. Responses SSE errors
    /// may instead carry the exact structured code without an HTTP prefix.
    static func isModelTurnLimitMessage(_ message: String) -> Bool {
        let text = message.lowercased()
        func matches(_ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }
        guard !matches(#"(?:\[(?:401|403|429)\]|\b(?:http|error|code|status|statuscode|status_code)[\s\"':=()_-]*(?:401|403|429)\b)"#) else { return false }
        let hasHundred = matches(#"(?<![0-9])100(?![0-9])"#)
        let exactCode = text.contains("[session_turn_limit_exceeded]")
            || matches(#"\"code\"\s*:\s*\"session_turn_limit_exceeded\""#)
        if exactCode {
            // The structured code is authoritative even when the wrapper also
            // prefixes an HTTP status such as [400]. Reject only a diagnostic
            // that explicitly names a different model-turn count (for example
            // 1000), not unrelated numeric metadata.
            let conflictingTurnCount = matches(#"(?:this conversation has reached|maximum\s+model\s+turns\s+exceeded)\s*\(?\s*(?!100(?![0-9]))[0-9]+"#)
                || matches(#"模型(?:已回复|回复次数超过限制)[（(\s]*(?!100(?![0-9]))[0-9]+\s*轮"#)
            return !conflictingTurnCount
        }
        guard matches(#"(?:\[400\]|\b(?:http|error|code|status|statuscode|status_code)[\s\"':=()_-]*400\b)"#),
              hasHundred else { return false }
        let english = matches(#"maximum\s+model\s+turns\s+exceeded\s*\(?100(?![0-9])\)?"#)
            || (matches(#"this conversation has reached\s+\d+\s+model turns"#)
                && matches(#"\b(?:compact|compaction|new conversation|new session)\b"#))
        let chinese = matches(#"模型回复次数超过限制[（(\s]*100\s*轮"#)
            || (matches(#"当前会话模型已回复\s*\d+\s*轮"#)
                && text.contains("达到上限")
                && (text.contains("压缩") || text.contains("新会话") || text.contains("新对话")))
        return english || chinese
    }

    /// Only provider diagnostics, never model text, quota or cancellation.
    var isModelTurnLimit: Bool {
        guard case .providerError(let message) = self else { return false }
        return Self.isModelTurnLimitMessage(message)
    }

    var isNetworkError: Bool {
        if case .networkError = self { return true }
        return false
    }

    /// Errors that should be retried with countdown on the same provider.
    /// Includes both network errors and transient server-side errors (5xx).
    var isRetryable: Bool {
        switch self {
        case .networkError, .transientError:
            return true
        case .invalidAPIKey, .providerError, .decodingError, .rateLimited, .raccoonRateLimited,
             .accountRestricted, .cancelled, .unknown:
            return false
        }
    }

    /// Errors that indicate the provider itself cannot serve this request
    /// (rate limit, invalid key, permanent provider-side rejection). These trigger
    /// an immediate fallback to the next model in a group, without retry countdown.
    ///
    /// Note: transientError and networkError are also fallbackable — after
    /// auto-retry is exhausted on the current model, group fallback kicks in.
    var fallbackReason: String {
        switch self {
        case .rateLimited, .raccoonRateLimited: return "Rate limited"
        case .accountRestricted(let code, _):
            return code.map { "Account restricted [\($0)]" } ?? "Account restricted"
        case .invalidAPIKey: return "Invalid API key"
        case .providerError(let msg): return "Provider error: \(String(msg.prefix(60)))"
        default: return "Error"
        }
    }

    var isFallbackable: Bool {
        if isModelTurnLimit { return false }
        switch self {
        case .rateLimited, .raccoonRateLimited, .accountRestricted, .invalidAPIKey, .providerError:
            // `.accountRestricted` stays fallbackable so a group can move to a
            // DIFFERENT account, but the per-instance gate
            // (`RaccoonAccountGate`) makes every sibling model of the SAME
            // account fail locally without a network request — retrying a
            // flagged account is what extends the ban.
            return true
        case .transientError, .networkError, .decodingError, .cancelled, .unknown:
            return false
        }
    }

    /// [T-fallback-503-budget] The HTTP status this error was mapped from, when
    /// the mapping site had one. nil for every non-HTTP condition.
    var httpStatusCode: Int? {
        if case .transientError(_, let code) = self { return code }
        return nil
    }

    /// A transient error the SERVER produced with a 5xx status — i.e. this
    /// model/deployment has no capacity right now, which another group member
    /// may well have. Distinct from a local/link transient (nil status), where
    /// switching models fixes nothing.
    var isServerCapacityTransient: Bool {
        guard let code = httpStatusCode else { return false }
        return (500...599).contains(code)
    }
}
