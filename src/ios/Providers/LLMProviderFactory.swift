import Foundation
import CryptoKit
import Security

/// Shared factory for creating LLMProvider instances from a ModelEntry.
/// Used by both the agent loop (AIChatViewModel) and minis-model-use offload bridge.
@MainActor
enum LLMProviderFactory {

    enum FactoryError: Error {
        case noInstance
        case noCredentials
        case voiceOnlyProvider
    }

    /// Create an LLMProvider for the given entry, looking up its ProviderInstance and credentials.
    /// - Parameter sessionId: the conversation this provider serves. Only used
    ///   by the OpenCode channel, where a request without one is a hard 400.
    ///   A call that belongs to no conversation passes
    ///   `OpenCodeChannel.oneOffSessionId()`.
    ///
    ///   [T-opencode-every-entry] Deliberately has no default: a `= nil`
    ///   default is how side paths ended up sending no id at all.
    ///
    ///   Prefer `makeProvider(for:resolveSessionId:)` for anything attached to a
    ///   live conversation: a fixed value here is captured once, and a draft's
    ///   promotion to a real session would not be picked up.
    static func makeProvider(for entry: ModelEntry, sessionId: String?) async throws -> any LLMProvider {
        try await makeProvider(for: entry, resolveSessionId: { sessionId })
    }

    /// [T-probe-thinking-off] Provider for a PROBE (speed test / Quick Test).
    ///
    /// Identical to `makeProvider` plus one flag: the request body must declare
    /// "thinking off". Without it a reasoning-capable model spends the probe's
    /// tiny `max_tokens` on hidden reasoning and returns empty `content`, so a
    /// perfectly working model shows no latency number or an empty reply.
    /// Deliberately a separate entry point — a real chat turn must keep the
    /// user's own thinking setting, and that one goes through the agent path.
    static func makeProbeProvider(for entry: ModelEntry, sessionId: String?) async throws -> any LLMProvider {
        let provider = try await makeProvider(for: entry, sessionId: sessionId)
        if let openAI = provider as? OpenAIProvider {
            openAI.probeThinkingOffRequested = true
        }
        return provider
    }

    /// Create an LLMProvider whose OpenCode session id is resolved **per
    /// request** rather than captured now.
    ///
    /// [T-opencode-dedicated-channel] This is the form every conversation
    /// should use. A provider outlives the draft→session promotion: a new chat
    /// builds its provider while `AIChatViewModel.sessionId` is still nil, and
    /// the real UUID only exists once `ensureSession()` persists the row on the
    /// first send. Capturing the id here left the FIRST turn of every new
    /// conversation with no `x-opencode-session` — a hard 400 from OpenCode Go,
    /// and cross-turn cache instability for anything that got past it.
    static func makeProvider(for entry: ModelEntry,
                             resolveSessionId: @escaping @Sendable () -> String?) async throws -> any LLMProvider {
        let store = ProviderConfigStore.shared
        guard let instance = store.instance(for: entry.providerInstanceId) else {
            throw FactoryError.noInstance
        }
        // [T-model-custom-params] / [T-opencode-dedicated-channel] One seam for
        // every OpenAI-family branch: the dedicated OpenCode channel, then the
        // entry's own overrides. Chained here rather than inside each `make*`
        // builder so the branches below cannot drift apart on which one
        // remembered to apply them.
        //
        // The channel is attached only for instances that belong to it, and it
        // installs a per-request hook rather than a snapshot header — see
        // `OpenCodeChannel.attach`.
        func finish(_ p: OpenAIProvider) -> OpenAIProvider {
            if instance.isOpenCodeChannel {
                OpenCodeChannel.attach(to: p, resolveSessionId: resolveSessionId)
            }
            return applyModelOverrides(p, entry: entry)
        }
        let openCode = finish
        switch instance.providerType {
        case .anthropic:
            return makeAnthropicProvider(instance: instance, model: entry.model)
        case .gemini:
            return await makeGeminiProvider(instance: instance, model: entry.model)
        case .openAI:
            return openCode(makeOpenAIProvider(instance: instance, model: entry.model))
        case .antigravity:
            return await makeAntigravityProvider(instance: instance, model: entry.model)
        case .openRouter:
            return openCode(makeOpenRouterProvider(instance: instance, model: entry.model))
        case .openAIResponses:
            return openCode(makeOpenAIResponsesProvider(instance: instance, model: entry.model))
        case .xAI:
            return openCode(makeXAIProvider(instance: instance, model: entry.model))
        case .kimiCode:
            return openCode(makeKimiProvider(instance: instance, model: entry.model))
        case .githubCopilot:
            return openCode(makeCopilotProvider(instance: instance, model: entry.model))
        case .workBuddyChina:
            return openCode(makeWorkBuddyChinaProvider(instance: instance, model: entry.model))
        case .workBuddyAI:
            return openCode(makeWorkBuddyAIProvider(instance: instance, model: entry.model))
        case .raccoon:
            return openCode(makeRaccoonProvider(instance: instance, model: entry.model))
        case .autoClaw:
            return openCode(makeAutoClawProvider(instance: instance, model: entry.model))
        case .trae, .traeInternational:
            // Auto has no working IDE-wire request (see TraeRemoteWire); it
            // goes over the Remote session wire the vendor's own client uses.
            if TraeRoute.usesRemoteSession(modelId: entry.model.id) {
                return TraeRemoteProvider(
                    instance: instance,
                    model: entry.model,
                    origin: TraeAccountManager.resolvedOrigin(instance: instance))
            }
            return openCode(makeTraeProvider(instance: instance, model: entry.model))
        case .unsupported:
            throw FactoryError.voiceOnlyProvider
        }
    }

    /// 32 lowercase hex characters, fresh each call.
    /// `nonisolated`: the per-request header closure that calls it is
    /// `@Sendable` and runs off the main actor.
    nonisolated static func randomHex(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, bytes, buffer.baseAddress!)
        }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    /// Stable hex derived from the account, used for the virtual device ids the
    /// client reports. Stable across restarts and distinct per account is the
    /// property that matters: a drifting id is what gets a request flagged.
    nonisolated static func stableHex(purpose: String, account: String, length: Int) -> String {
        let digest = SHA256.hash(data: Data("agenthub:\(purpose):\(account)".utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(length))
    }

    /// Inject the instance's custom `User-Agent` into an OpenAI-family provider's
    /// `extraHeaders` (which every request builder applies — chat/responses/models/
    /// image). Only for custom-base OpenAI/Anthropic-compat instances that are NOT
    /// OAuth: Codex OAuth requires its own `codex_cli_rs/...` UA to be accepted, so
    /// we never clobber it. Merges into any existing extraHeaders (e.g. OpenRouter
    /// attribution). No-op when no custom UA is set → default UA unchanged.
    /// Called from inside each OpenAI-family builder so BOTH makeProvider() and
    /// AIChatViewModel.makeAgentProvider() (which calls the builders directly) apply it.
    /// [T-ios-azure-openai] Flip the provider into Azure mode (api-key header +
    /// Azure URL) for instances that opted in. No-op (and zero behavior change)
    /// when azureMode is off, so non-Azure OpenAI/Responses instances are unaffected.
    @discardableResult
    static func applyAzure(_ provider: OpenAIProvider, instance: ProviderInstance) -> OpenAIProvider {
        if instance.azureMode { provider.isAzure = true }
        return provider
    }

    // MARK: - OpenCode Go
    //
    // [T-opencode-dedicated-channel] The header injection that used to live
    // here (`openCodeSessionHeader` / `isOpenCodeBaseURL` /
    // `applyOpenCodeSession`) has MOVED to `OpenCodeChannel`, and changed
    // shape while moving.
    //
    // It is no longer a base-URL sniff that stamps `extraHeaders` at
    // construction. Two things were wrong with that and neither was fixable by
    // improving the sniff: a provider is built while a new chat is still a
    // draft, so the captured id was nil for the FIRST turn of every
    // conversation (a hard 400 from OpenCode Go, then cache instability); and
    // sniffing asks "does this URL look like OpenCode" when the question is
    // "did the user configure this instance as OpenCode", which a self-hosted
    // relay answers differently.
    //
    // Channel membership is now `ProviderInstance.isOpenCodeChannel`, and the
    // id is resolved per request through `perRequestHeaders`. See
    // `OpenCodeChannel` for the full rationale.

    /// [T-model-custom-params] Carry the entry's user overrides onto the
    /// provider: custom headers, temperature, top_p and extra body params.
    ///
    /// Applied at construction, next to the other `apply*` steps, because the
    /// overrides belong to the ENTRY and the provider only knows its
    /// `LLMModel` — the entry is the single place that pairs a model with the
    /// user's edits to it.
    ///
    /// Headers go through `extraHeaders`, which every OpenAI request builder
    /// already applies. They are merged LAST so a per-model header wins over a
    /// provider-wide one; that is the point of setting it on one model. The
    /// reserved auth/routing keys are refused rather than merged — overwriting
    /// `Authorization` here would silently break the request with a value the
    /// settings screen never intended to be a credential.
    ///
    /// Entirely no-op when the entry has no overrides, so an unconfigured
    /// model builds exactly the request it did before.
    @discardableResult
    static func applyModelOverrides(_ provider: OpenAIProvider, entry: ModelEntry) -> OpenAIProvider {
        let o = entry.overrides
        if let headers = o.customHeaders, !headers.isEmpty {
            for (k, v) in headers where !isReservedOverrideHeader(k) {
                provider.extraHeaders[k] = v
            }
        }
        if let t = o.temperature { provider.overrideTemperature = t }
        if let p = o.topP { provider.overrideTopP = p }
        if let extra = o.extraBodyParams, !extra.isEmpty {
            provider.overrideExtraBody = extra
        }
        return provider
    }

    /// Headers a per-model override must never set.
    ///
    /// `Authorization` / `api-key` / `x-api-key` carry the credential the
    /// provider just resolved; `Content-Type` and `Content-Length` describe a
    /// body the encoder owns; `Host` routes the request. Letting a text field
    /// in the model editor replace any of these turns a settings typo into a
    /// failed or misrouted call with no obvious cause.
    static func isReservedOverrideHeader(_ name: String) -> Bool {
        let reserved: Set<String> = [
            "authorization", "api-key", "x-api-key", "anthropic-version",
            "content-type", "content-length", "host",
        ]
        return reserved.contains(name.lowercased())
    }

    @discardableResult
    static func applyCustomUserAgent(_ provider: OpenAIProvider, instance: ProviderInstance) -> OpenAIProvider {
        // OAuth (Codex) requires its own `codex_cli_rs/...` UA — never touch it.
        guard !provider.isOAuth else { return provider }
        // A user-set per-provider custom UA wins (only honored for
        // custom-base proxy/relay instances, per supportsCustomUserAgent).
        if instance.supportsCustomUserAgent, let ua = instance.effectiveCustomUserAgent {
            provider.extraHeaders["User-Agent"] = ua
            return provider
        }
        // Otherwise inject the app default UA so outbound requests carry the
        // marketing version (Minis/1.10 …) instead of URLSession's build-number
        // default (Minis/1 CFNetwork/… Darwin/…). Don't clobber a UA another
        // builder already set (e.g. some future provider-specific UA).
        if provider.extraHeaders["User-Agent"] == nil {
            provider.extraHeaders["User-Agent"] = MinisUserAgent.default
        }
        return provider
    }

    // MARK: - Per-Provider Builders

    static func makeAnthropicProvider(instance: ProviderInstance, model: LLMModel) -> AnthropicProvider {
        let customBase = instance.effectiveCustomBaseURL
        let appendV1 = instance.appendV1Suffix
        // Only custom-base Anthropic-compat (proxy/relay) instances get a custom UA.
        // The OAuth (Claude Code) path below is deliberately excluded — its required
        // `claude-cli/...` UA is set in OAuthURLProtocol and must not be overridden.
        let ua = instance.supportsCustomUserAgent ? instance.effectiveCustomUserAgent : nil
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let netTag = NetworkSessionFactory.tag(forProvider: instance.id)
        switch instance.credentialType {
        case .apiKey:
            let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
            // No user custom UA → send the app default (Minis/<marketing>) so the
            // SDK (which sets no UA itself) doesn't fall back to URLSession's
            // build-number default. OAuth branches below keep nil so the
            // claude-cli UA set in OAuthURLProtocol is preserved.
            return AnthropicProvider(apiKey: key, model: model, basePath: customBase, appendV1Suffix: appendV1, customUserAgent: ua ?? MinisUserAgent.default, networkTag: netTag)
        case .oauth:
            if let manualToken = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") {
                return AnthropicProvider(manualToken: manualToken, model: model, basePath: customBase, appendV1Suffix: appendV1, customUserAgent: ua, networkTag: netTag)
            }
            let iid = instance.id
            return AnthropicProvider(
                oauthTokenProvider: { try await ClaudeOAuthManager.shared.validAccessToken(instanceId: iid) },
                model: model,
                basePath: customBase,
                appendV1Suffix: appendV1,
                quotaInstanceId: iid,
                networkTag: netTag
            )
        }
    }

    static func makeGeminiProvider(instance: ProviderInstance, model: LLMModel) async -> GeminiProvider {
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let p = await makeGeminiProviderUnrouted(instance: instance, model: model)
        p.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        return p
    }

    private static func makeGeminiProviderUnrouted(instance: ProviderInstance, model: LLMModel) async -> GeminiProvider {
        let customBase = instance.effectiveCustomBaseURL
        switch instance.credentialType {
        case .apiKey:
            let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
            return GeminiProvider(apiKey: key, model: model, customBasePath: customBase)
        case .oauth:
            if let manualToken = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") {
                return GeminiProvider(apiKey: manualToken, model: model, customBasePath: customBase)
            }
            let iid = instance.id
            if GeminiOAuthManager.shared.gcpProjectID(instanceId: iid) == nil {
                await GeminiOAuthManager.shared.discoverProjectIfNeeded(instanceId: iid)
            }
            let provider = GeminiProvider(
                oauthTokenProvider: { try await GeminiOAuthManager.shared.validAccessToken(instanceId: iid) },
                model: model,
                customBasePath: customBase
            )
            provider.gcpProjectID = GeminiOAuthManager.shared.gcpProjectID(instanceId: iid)
            return provider
        }
    }

    static func makeOpenAIProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let p = makeOpenAIProviderUnrouted(instance: instance, model: model)
        p.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        return p
    }

    private static func makeOpenAIProviderUnrouted(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let customBase = instance.effectiveCustomBaseURL
        let appendV1 = instance.appendV1Suffix
        // Mistral's chat-completions endpoint rejects `max_completion_tokens`
        // (newer OpenAI parameter name) and `stream_options` with HTTP 422,
        // and ALSO rejects the `reasoning: {effort: …}` body. Reuse the
        // OpenRouter `max_tokens` body builder via `useOpenRouterCompat`
        // (it switches max_tokens + drops stream_options at once) but mark
        // `isMistral` so the agent loop skips the OpenRouter thinking-param
        // auto-inject.
        let isMistral = (customBase ?? "").lowercased().contains("mistral.ai")
        func configure(_ p: OpenAIProvider) -> OpenAIProvider {
            if isMistral {
                p.useOpenRouterCompat = true
                p.isMistral = true
            }
            // [T-thinking-rules-phase2] Carry the instance id so the thinking resolver can
            // load this provider's user-authored rules. Set for every OpenAI-family
            // provider, not just Mistral.
            p.providerInstanceId = instance.id
            return p
        }
        switch instance.credentialType {
        case .apiKey:
            let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
            return applyAzure(applyCustomUserAgent(configure(OpenAIProvider(apiKey: key, model: model, customBaseURL: customBase, appendV1Suffix: appendV1)), instance: instance), instance: instance)
        case .oauth:
            if let manualToken = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") {
                return applyCustomUserAgent(configure(OpenAIProvider(apiKey: manualToken, model: model, customBaseURL: customBase, appendV1Suffix: appendV1)), instance: instance)
            }
            let iid = instance.id
            let provider = OpenAIProvider(
                oauthTokenProvider: { try await CodexOAuthManager.shared.validAccessToken(instanceId: iid) },
                model: model
            )
            provider.codexAccountId = CodexOAuthManager.shared.accountId(instanceId: iid)
            provider.quotaInstanceId = iid
            return provider
        }
    }

    static func makeOpenRouterProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let p = makeOpenRouterProviderUnrouted(instance: instance, model: model)
        p.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        return p
    }

    private static func makeOpenRouterProviderUnrouted(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let key: String
        if instance.credentialType == .oauth,
           let manualToken = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") {
            key = manualToken
        } else {
            key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
        }
        let customBase = instance.effectiveCustomBaseURL
        let provider = OpenAIProvider(apiKey: key, model: model, customBaseURL: customBase ?? "https://openrouter.ai/api", appendV1Suffix: customBase == nil)
        provider.extraHeaders = [
            "HTTP-Referer": "https://github.com/OpenMinis/OpenMinis",
            "X-Title": "Minis App",
        ]
        provider.useOpenRouterCompat = true
        return applyCustomUserAgent(provider, instance: instance)
    }

    static func makeOpenAIResponsesProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let p = makeOpenAIResponsesProviderUnrouted(instance: instance, model: model)
        p.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        return p
    }

    private static func makeOpenAIResponsesProviderUnrouted(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let customBase = instance.effectiveCustomBaseURL
        let appendV1 = instance.appendV1Suffix
        // Both credential types are valid for Responses API instances
        // (e.g. an OpenAI2 instance configured with the user's Codex
        // OAuth login). Previously this branch only loaded an API key
        // and silently produced an empty-auth request when the user had
        // OAuth-only credentials — that's the model-use "Codex model
        // call fails" case (T-model-use-codex-responses-api-34889).
        switch instance.credentialType {
        case .apiKey:
            let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
            let provider = OpenAIProvider(apiKey: key, model: model, customBaseURL: customBase, appendV1Suffix: appendV1)
            provider.forceResponsesAPI = true
            return applyAzure(applyCustomUserAgent(provider, instance: instance), instance: instance)
        case .oauth:
            if let manualToken = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") {
                let provider = OpenAIProvider(apiKey: manualToken, model: model, customBaseURL: customBase, appendV1Suffix: appendV1)
                provider.forceResponsesAPI = true
                return applyCustomUserAgent(provider, instance: instance)
            }
            let iid = instance.id
            let provider = OpenAIProvider(
                oauthTokenProvider: { try await CodexOAuthManager.shared.validAccessToken(instanceId: iid) },
                model: model
            )
            provider.customBaseURL = customBase
            provider.appendV1Suffix = appendV1
            provider.forceResponsesAPI = true
            provider.codexAccountId = CodexOAuthManager.shared.accountId(instanceId: iid)
            provider.quotaInstanceId = iid
            return provider
        }
    }

    /// Kimi Code / Coding Plan — OpenAI-compatible coding upstream reached with
    /// the device-code OAuth bearer. Mirrors makeXAIProvider (custom base +
    /// OAuth bearer through OpenAIProvider).
    /// [T-copilot-provider] GitHub Copilot. UNOFFICIAL — see CopilotConstants.
    ///
    /// Rides `OpenAIProvider` because the chat surface below
    /// `api.githubcopilot.com` is OpenAI-compatible; what is Copilot-specific is
    /// the credential and a fixed set of headers, and both have a seam here
    /// already (`oauthTokenProvider`, `extraHeaders`).
    ///
    /// The token closure returns the SHORT-LIVED session token, minting one from
    /// the stored GitHub token whenever the cached one is near expiry — so the
    /// two-layer lifetime is invisible above this line.
    ///
    /// The headers applied here are the static ones. `X-Initiator` and
    /// `Copilot-Vision-Request` genuinely vary per request, and this builder
    /// cannot see the message list; they are handled at the request site rather
    /// than pinned to a wrong constant value here.
    ///
    /// [T-copilot-per-request-headers] That request site is now real. The
    /// closure below is called by the OpenAI request builders with the outgoing
    /// body, which is the first point that knows whether this turn is
    /// agent-driven and whether images are attached. Before this, the per-request
    /// headers were computed by a function nothing called, so they never shipped.
    /// Tencent WorkBuddy China uses an OpenAI-compatible streaming endpoint.
    /// The endpoint already contains /v2, so /v1 must not be appended.
    /// OAuth login and account-bound headers are handled separately; this
    /// builder also honors a manually supplied bearer token for testing.
    static func makeWorkBuddyChinaProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        makeWorkBuddyProvider(instance: instance, model: model, region: .china)
    }

    /// WorkBuddy AI, the international build. Shares every line of the China
    /// builder except the facts in `WorkBuddyRegion`.
    static func makeWorkBuddyAIProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        makeWorkBuddyProvider(instance: instance, model: model, region: .international)
    }

    static func makeWorkBuddyProvider(
        instance: ProviderInstance,
        model: LLMModel,
        region: WorkBuddyRegion
    ) -> OpenAIProvider {
        let instanceId = instance.id
        let provider: OpenAIProvider
        if instance.credentialType == .oauth {
            provider = OpenAIProvider(
                oauthTokenProvider: {
                    try await WorkBuddyChinaOAuthManager.shared.validAccessToken(instanceId: instanceId)
                },
                model: model
            )
        } else {
            let token = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
            provider = OpenAIProvider(
                apiKey: token,
                model: model,
                customBaseURL: instance.effectiveCustomBaseURL ?? region.chatBase,
                appendV1Suffix: false
            )
        }
        provider.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        // Eligibility belongs to the construction instance (OAuth + canonical
        // native endpoint), not the currently selected model at response time.
        provider.nativeBalanceContext = NativeBalanceRequestContext.make(instance: instance)
        provider.customBaseURL = instance.effectiveCustomBaseURL ?? region.chatBase
        provider.appendV1Suffix = false
        provider.extraHeaders.merge([
            "User-Agent": region.userAgent,
            "X-Product": "SaaS",
            "X-IDE-Type": region.ideName,
            "X-IDE-Name": region.ideName,
            "X-IDE-Version": region.clientVersion,
            "X-Requested-With": "XMLHttpRequest",
            "X-Agent-Intent": "craft",
            "X-Agent-Purpose": "conversation",
            "Accept-Language": region.acceptLanguage,
        ]) { _, new in new }
        if region == .international {
            // The international gateway runs a channel-verification pass that
            // the China build does not: a request without the desktop
            // client's full fingerprint is rejected with `400 code 11128`
            // "request illegal — this call failed channel verification".
            // The set below is the one AgentHub sends (its workbuddy_ai
            // channel), read off a capture of the official client.
            let uid = ProviderKeychainHelper.loadOAuthString(
                instanceId: instance.id, account: "workbuddy-user-id") ?? ""
            provider.extraHeaders.merge([
                "accept": "application/json, text/event-stream",
                "origin": region.pluginHost,
                "referer": region.pluginHost + "/",
                "x-codebuddy-request": "1",
                // Per-account virtual device: stable across restarts and
                // different between accounts, which is what the client has.
                "x-machine-id": Self.stableHex(purpose: "machine", account: uid, length: 36),
                "x-session-id": Self.stableHex(purpose: "session", account: uid, length: 36),
                "x-no-enterprise-id": "1",
                "x-domain": region.domain,
            ]) { _, new in new }
        }
        if region.requiresLeadingSystemMessage {
            // The international build answers 400 code 11128 ("first message
            // is not system prompt") to a conversation that does not open with
            // one, so a minimal one is inserted when the turn has none.
            let placeholder = "You are a helpful assistant."
            provider.bodyTransform = { body in
                var out = body
                if var messages = out["messages"] as? [[String: Any]] {
                    let first = messages.first?["role"] as? String
                    if first != "system" && first != "developer" {
                        messages.insert(["role": "system", "content": placeholder], at: 0)
                        out["messages"] = messages
                    }
                }
                // The official CLI always asks for usage in the last frame.
                if out["stream_options"] == nil {
                    out["stream_options"] = ["include_usage": true]
                }
                // `max_completion_tokens` is not understood upstream; the
                // official client translates it before sending.
                if let mct = out["max_completion_tokens"] as? Int, mct > 0,
                   out["max_tokens"] == nil {
                    out["max_tokens"] = mct
                }
                out.removeValue(forKey: "max_completion_tokens")
                return out
            }
        }
        // WorkBuddy's gateway expects request identifiers in the desktop client's
        // chat headers. This provider hook runs for each outbound request.
        if region == .international {
            // The full B3 conversation group. The gateway aggregates a turn by
            // x-conversation-request-id, and B3 only accepts a 16/32-hex
            // trace id — the names are lowercase here because that is how the
            // captured client sends them.
            provider.perRequestHeaders = { _ in
                let conversationID = Self.randomHex(16)
                let messageID = Self.randomHex(16)
                return [
                    "x-conversation-request-id": conversationID,
                    "x-conversation-message-id": messageID,
                    "x-request-id": messageID,
                    "x-root-request-id": conversationID,
                    "x-trace-id": conversationID,
                    "x-b3-traceid": conversationID,
                    "x-b3-spanid": String(messageID.prefix(16)),
                    "x-b3-sampled": "1",
                ]
            }
        } else {
            provider.perRequestHeaders = { _ in
                let requestID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                return [
                    "X-Conversation-Message-ID": requestID,
                    "X-Request-ID": requestID,
                    "X-Conversation-Request-ID": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                ]
            }
        }
        if instance.credentialType == .oauth {
            if let userID = ProviderKeychainHelper.loadOAuthString(
                instanceId: instance.id, account: "workbuddy-user-id"
            ), !userID.isEmpty {
                provider.extraHeaders[region == .international ? "x-user-id" : "X-User-Id"] = userID
            }
            // The international build already carries `x-domain` in its
            // fingerprint block above; setting a second, differently-cased
            // copy would send the header twice.
            if region == .china,
               let domain = ProviderKeychainHelper.loadOAuthString(
                instanceId: instance.id, account: "workbuddy-domain"
            ), !domain.isEmpty {
                provider.extraHeaders["X-Domain"] = domain
            }
            if let enterpriseID = ProviderKeychainHelper.loadOAuthString(
                instanceId: instance.id, account: "workbuddy-enterprise-id"
            ), !enterpriseID.isEmpty {
                provider.extraHeaders["X-Enterprise-Id"] = enterpriseID
                provider.extraHeaders["X-Tenant-Id"] = enterpriseID
            }
        }
        return provider
    }

    /// SenseTime Raccoon (小浣熊) — OpenAI-compatible Chat Completions at
    /// `https://xiaohuanxiong.com/api/web/llm/v2/chat/completions`.
    ///
    /// The upstream base already ends in `/v2`, so `/v1` must NOT be appended.
    /// A manually pasted bearer token (the vendor's own web client shows one)
    /// wins over the managed OAuth session, mirroring the other OpenAI-family
    /// builders — that is what lets a user try the provider without the
    /// browser flow.
    static func makeRaccoonProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let iid = instance.id
        let base = instance.effectiveCustomBaseURL ?? RaccoonOAuthFlow.llmBase
        let provider: OpenAIProvider
        if let manual = ProviderKeychainHelper.loadOAuthString(
            instanceId: iid, account: "manual-oauth-token"
        ), !manual.isEmpty {
            provider = OpenAIProvider(
                apiKey: manual, model: model, customBaseURL: base, appendV1Suffix: false)
        } else {
            provider = OpenAIProvider(
                oauthTokenProvider: { try await RaccoonOAuthManager.shared.validAccessToken(instanceId: iid) },
                model: model
            )
            // The OAuth branch of the initializer leaves these at their defaults
            // (no base, /v1 appended) which would target api.openai.com.
            provider.customBaseURL = base
            provider.appendV1Suffix = false
        }
        provider.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        provider.isRaccoonProvider = true
        // [T-raccoon-risk-control] Account-level restriction gate: a flagged
        // account must not be retried, because every request sent while it is
        // flagged is new evidence for the ban and extends it.
        provider.raccoonInstanceId = iid
        // [T-raccoon-client-headers] The gateway distinguishes the desktop
        // client from a browser session on these headers. `X-Client-Platform`
        // and `X-Raccoon-Language` are what the official Windows client sends;
        // `X-Org-Code` names the workspace the request bills to, and a
        // workspace account's models are refused without it even when the
        // bearer is valid (the catalog keeps working, which is why this used
        // to look like "all models are down").
        //
        // `X-Client-Device-ID` / `X-Client-Version` are what makes the request
        // belong to the device the session was bound to. Omitting them is what
        // earns `200108` / `200109`: the gateway sees "a trusted device, plus a
        // stranger session calling models". The id is derived from the account
        // id, so it is stable across launches — a random id per launch would
        // read as a new device every time, which is worse.
        var headers: [String: String] = [
            "User-Agent": RaccoonOAuthFlow.userAgent,
            "Accept": "*/*",
            "X-Client-Platform": RaccoonDeviceIdentity.platform,
            "X-Raccoon-Language": "zh",
        ]
        let raccoonUserID = ProviderKeychainHelper.loadOAuthString(
            instanceId: iid, account: RaccoonKeychain.userID)
        let deviceID = RaccoonDeviceIdentity.deviceID(userID: raccoonUserID)
        for (key, value) in RaccoonDeviceIdentity.clientHeaders(deviceID: deviceID) {
            headers[key] = value
        }
        if let org = ProviderKeychainHelper.loadOAuthString(
            instanceId: iid, account: RaccoonKeychain.orgCode
        ), !org.isEmpty {
            headers["X-Org-Code"] = org
        }
        provider.extraHeaders.merge(headers) { _, new in new }
        return provider
    }

    /// AutoClaw (智谱 AutoGLM 桌面端) — OpenAI-compatible Chat Completions at
    /// `{root}/autoclaw-proxy/proxy/autoclaw/chat/completions`.
    ///
    /// Three facts differ from a normal OpenAI-compatible provider, and all of
    /// them are gateway-side validation rather than features:
    ///   * the bearer rides in `X-Authorization`;
    ///   * `X-Request-Model` carries the FULL route id (which is the model id
    ///     here), while `body.model` must be the same id with the route prefix
    ///     stripped — one of them wrong means the wrong billing channel or an
    ///     unknown model;
    ///   * `max_tokens` below 10000 and a system prompt without the client
    ///     identity line each answer a bodyless `406`, so the body is
    ///     normalised through `AutoClawAPI.normalizeBody`.
    static func makeAutoClawProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let iid = instance.id
        let base = AutoClawAPI.llmBase(root: instance.effectiveCustomBaseURL)
        let provider: OpenAIProvider
        if let manual = ProviderKeychainHelper.loadOAuthString(
            instanceId: iid, account: "manual-oauth-token"
        ), !manual.isEmpty {
            provider = OpenAIProvider(
                apiKey: manual, model: model, customBaseURL: base, appendV1Suffix: false)
        } else {
            provider = OpenAIProvider(
                oauthTokenProvider: { try await AutoClawAccountManager.shared.validAccessToken(instanceId: iid) },
                model: model
            )
            // The OAuth initializer leaves these at their defaults (no base,
            // /v1 appended), which would target api.openai.com.
            provider.customBaseURL = base
            provider.appendV1Suffix = false
        }
        provider.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        provider.authHeaderName = "X-Authorization"
        provider.extraHeaders.merge([
            "User-Agent": AutoClawAPI.userAgent,
            "accept": "*/*",
            // x-tm must never be "linux" on this domain.
            "x-tm": "win",
            "x-product": "autoclaw",
            "x-client-type": "pc",
            "x-version": AutoClawAPI.clientVersion,
            "x-lang": "zh-CN",
            "x-channel": "official",
            "x_trace_id": "autoclaw-desktop",
            "x-request-model": model.id,
        ]) { _, new in new }
        provider.perRequestHeaders = { _ in
            ["x-request-id": UUID().uuidString.lowercased()]
        }
        provider.bodyTransform = { AutoClawAPI.normalizeBody($0) }
        return provider
    }

    /// Trae (字节跳动 IDE).
    ///
    /// Four things differ from a normal OpenAI-compatible provider, and all are
    /// gateway validation rather than features:
    ///
    ///   * the credential rides in THREE headers, prefixed `Cloud-IDE-JWT `;
    ///   * `body.model` and `body.config_name` must both name the model, and the
    ///     `function` field picks the roster that may call it;
    ///   * message content is a text-block array and tool `parameters` a JSON
    ///     string (handled in `TraeAPI.mendedBody`);
    ///   * the response is `event: output/token_usage/done`, not chunks, so a
    ///     translator rewrites each frame before the usual parser sees it.
    static func makeTraeProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let iid = instance.id
        // The two builds have different chat hosts, and the sign-in records
        // which one this account belongs to.
        let origin = TraeAccountManager.resolvedOrigin(instance: instance)
        let expectedSite: TraeAPI.Site? = instance.providerType == .traeInternational ? .international : nil
        let provider: OpenAIProvider
        if let manual = ProviderKeychainHelper.loadOAuthString(
            instanceId: iid, account: "manual-oauth-token"
        ), !manual.isEmpty {
            provider = OpenAIProvider(
                apiKey: manual, model: model, customBaseURL: origin, appendV1Suffix: false)
        } else {
            provider = OpenAIProvider(
                oauthTokenProvider: { try await TraeAccountManager.shared.validAccessToken(instanceId: iid, expectedSite: expectedSite) },
                model: model
            )
            // The OAuth initializer leaves these at their defaults (no base URL,
            // /v1 appended), which would target api.openai.com.
            provider.customBaseURL = origin
            provider.appendV1Suffix = false
            // A stale access token gets exactly one renewal attempt; manual
            // pasted tokens intentionally do not install this hook.
            provider.oauthRefreshOnUnauthorized = {
                _ = try await TraeAccountManager.shared.validAccessToken(
                    instanceId: iid, expectedSite: expectedSite, forceRefresh: true)
            }
            // A manual-token provider is not the managed native billing account.
            provider.nativeBalanceContext = NativeBalanceRequestContext.make(instance: instance)
        }
        provider.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        provider.authHeaderName = "Authorization"
        provider.authHeaderPrefix = "Cloud-IDE-JWT "
        provider.absoluteEndpointOverride = TraeAPI.chatPath
        let functions = TraeAPI.ModelFunctions.shared
        provider.extraHeaders.merge(TraeAPI.clientHeaders()) { _, new in new }
        provider.extraHeaders["Accept"] = "text/event-stream"
        provider.extraAuthHeaders = { token in
            let ids = TraeAccountManager.extraHeaderValues(instanceId: iid)
            var headers = TraeAPI.accountHeaders(
                token: token,
                userID: ids.userID,
                machineID: ids.machineID,
                deviceID: ids.deviceID
            )
            let identity = origin + ":" + TraeAPI.derivedMachineID(token)
            if functions.needsDirectory(identity: identity) {
                let directoryHeaders = TraeAPI.clientHeaders().merging(headers) { _, new in new }
                let entries = await TraeAPI.roster(origin: origin, headers: directoryHeaders)
                try Task.checkCancellation()
                functions.store(entries, identity: identity)
            }
            headers.removeValue(forKey: "Authorization")
            return headers
        }
        provider.bodyTransform = { body in
            // [T-trae-roster-cache] The roster decides which `function` may
            // call this model. When it could not be read we still send the
            // default (the request may work for a default-roster model), but
            // the shared cache remembers the failure so the surface can say
            // "roster unavailable" instead of blaming the model.
            TraeAPI.mendedBody(body, model: model.id, function: functions.function(for: model.id))
        }
        provider.streamTranslator = TraeDialect()
        return provider
    }

    static func makeCopilotProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let p = makeCopilotProviderUnrouted(instance: instance, model: model)
        p.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        return p
    }

    private static func makeCopilotProviderUnrouted(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let iid = instance.id
        let provider = OpenAIProvider(
            oauthTokenProvider: { try await CopilotOAuthManager.shared.validSessionToken(instanceId: iid) },
            model: model
        )
        provider.customBaseURL = instance.effectiveCustomBaseURL ?? CopilotConstants.apiBaseURL
        // Endpoints are `/chat/completions` and `/models` directly under the
        // host — no `/v1` segment, unlike most OpenAI-compatible vendors.
        provider.appendV1Suffix = false
        provider.extraHeaders.merge(CopilotConstants.baseHeaders) { _, new in new }
        provider.perRequestHeaders = { body in
            CopilotConstants.perRequestHeaders(forBody: body)
        }
        return provider
    }

    static func makeKimiProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let p = makeKimiProviderUnrouted(instance: instance, model: model)
        p.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        return p
    }

    private static func makeKimiProviderUnrouted(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let customBase = instance.effectiveCustomBaseURL ?? "https://api.kimi.com/coding"
        // The default Kimi coding base is `…/coding` WITHOUT `/v1`; the real
        // endpoints are `/coding/v1/chat/completions` and `/coding/v1/models`
        // (verified: `/coding/chat/completions` 404s, `/coding/v1/…` needs auth).
        // So append `/v1` for the default base; a user-supplied custom base keeps
        // their own appendV1 preference.
        let appendV1 = instance.effectiveCustomBaseURL == nil ? true : instance.appendV1Suffix
        switch instance.credentialType {
        case .apiKey:
            let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
            return applyCustomUserAgent(OpenAIProvider(apiKey: key, model: model, customBaseURL: customBase, appendV1Suffix: appendV1), instance: instance)
        case .oauth:
            // [T-kimi-manual-token-ignored] A manually-pasted bearer token has
            // to be honoured here, exactly as the Anthropic / Gemini / xAI
            // branches do. "Or Configure Manually" saves the token under
            // `manual-oauth-token` with `credentialType: .oauth`, and its own
            // footer names Kimi as the intended use case ("For third-party
            // Coding Plans (e.g. MiniMax, Kimi) … enter the API base URL and
            // bearer token manually"). Without this check the token was stored
            // and displayed as configured, then ignored: the branch went
            // straight to the device-flow manager, which found no device-flow
            // token and failed with "Kimi: no OAuth token found" — an error that
            // makes no sense to a user who just supplied one.
            if let manualToken = ProviderKeychainHelper.loadOAuthString(
                instanceId: instance.id, account: "manual-oauth-token") {
                return applyCustomUserAgent(
                    OpenAIProvider(apiKey: manualToken, model: model,
                                   customBaseURL: customBase, appendV1Suffix: appendV1),
                    instance: instance)
            }
            let iid = instance.id
            let provider = OpenAIProvider(
                oauthTokenProvider: { try await KimiOAuthManager.shared.validAccessToken(instanceId: iid) },
                model: model
            )
            provider.customBaseURL = customBase
            provider.appendV1Suffix = appendV1
            return provider
        }
    }

    static func makeXAIProvider(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let p = makeXAIProviderUnrouted(instance: instance, model: model)
        p.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        return p
    }

    private static func makeXAIProviderUnrouted(instance: ProviderInstance, model: LLMModel) -> OpenAIProvider {
        let customBase = instance.effectiveCustomBaseURL ?? "https://api.x.ai/v1"
        // Custom base ships with /v1 — never re-append.
        let appendV1 = instance.effectiveCustomBaseURL == nil ? false : instance.appendV1Suffix
        switch instance.credentialType {
        case .apiKey:
            let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
            return applyCustomUserAgent(OpenAIProvider(apiKey: key, model: model, customBaseURL: customBase, appendV1Suffix: appendV1), instance: instance)
        case .oauth:
            if let manualToken = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") {
                return applyCustomUserAgent(OpenAIProvider(apiKey: manualToken, model: model, customBaseURL: customBase, appendV1Suffix: appendV1), instance: instance)
            }
            let iid = instance.id
            let provider = OpenAIProvider(
                oauthTokenProvider: { try await XAIOAuthManager.shared.validAccessToken(instanceId: iid) },
                model: model
            )
            provider.customBaseURL = customBase
            provider.appendV1Suffix = appendV1
            return provider
        }
    }

    static func makeAntigravityProvider(instance: ProviderInstance, model: LLMModel) async -> AntigravityProvider {
        // [T-net-ios-phase3] Settings > Network route of this instance.
        let p = await makeAntigravityProviderUnrouted(instance: instance, model: model)
        p.networkTag = NetworkSessionFactory.tag(forProvider: instance.id)
        return p
    }

    private static func makeAntigravityProviderUnrouted(instance: ProviderInstance, model: LLMModel) async -> AntigravityProvider {
        let iid = instance.id
        if AntigravityOAuthManager.shared.projectID(instanceId: iid) == nil {
            await AntigravityOAuthManager.shared.discoverProjectIfNeeded(instanceId: iid)
        }
        let provider = AntigravityProvider(
            oauthTokenProvider: { try await AntigravityOAuthManager.shared.validAccessToken(instanceId: iid) },
            model: model
        )
        provider.projectID = AntigravityOAuthManager.shared.projectID(instanceId: iid)
        if let baseURL = AntigravityOAuthManager.shared.resolvedBaseURL(instanceId: iid) {
            provider.activeBaseURL = baseURL
        }
        return provider
    }
}
