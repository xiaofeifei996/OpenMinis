// Production declarations are inserted verbatim by test_auto_compact_turns.py.
// No provider requests, app launch or UserDefaults.standard reads/writes.
import Foundation
import CryptoKit

/*@@POLICY@@*/
/*@@TOKEN_POLICY@@*/
/*@@RATE_LIMIT@@*/
/*@@WIRE_IDS@@*/
/*@@ERROR@@*/
/*@@PREFLIGHT@@*/
/*@@CANCEL_CHECK@@*/

// Only dependencies of production AgentMessage/cache derivation are stubbed.
struct ReasoningEcho: Sendable {
    enum Item: Sendable { case openaiReasoning(id: String, encryptedContent: String?, summary: [String]) }
    var providerKind = "openai-responses"
    var modelId = "test-model"
    var items: [Item]
    var upstreamIdentity: String? = "test-upstream"
}
struct AppLogger {
    func info(_ text: String) {}
    func warning(_ text: String) {}
}
enum VisionGroupResolver {
    static func visionImagePathNote(linuxPath: String?) -> String? { linuxPath }
}
enum Modality: Hashable { case imageInput }
struct Capabilities { var supportedModalities: Set<Modality> = [.imageInput] }
struct Model { var id = "test-model"; var capabilities = Capabilities() }
enum AgentContentPart {
    case text(String)
    case toolUse(id: String, name: String, input: [String: Any], isOffloadedArgument: Bool = false)
    case toolResult(id: String, name: String, content: String, isError: Bool, imageData: Data? = nil, imageMimeType: String? = nil, pageURL: String? = nil, imageLinuxPath: String? = nil, isOffloadReadback: Bool = false)
    case imageData(data: Data, mimeType: String, linuxPath: String? = nil)
}
/*@@MESSAGE@@*/
struct OpenAIProvider {
    var customBaseURL: String? = nil
    var isAzure = false
    var forceResponsesAPI = false
    var usesChatCompletionsAPI = false
}
struct ResponsesProduction {
    var provider = OpenAIProvider()
    /*@@PROVIDER_COUNT@@*/
    let model = Model()
    let logger = AppLogger()
    let reasoningUpstreamIdentity = "test-upstream"
    static let responsesAPIProviderKind = "openai-responses"
    private static let maxResponsesAPIIdLength = 64
    /*@@CONVERT@@*/
    /*@@SANITIZE@@*/
    /*@@SPLIT_ID@@*/
    /*@@CAP_ID@@*/
}

struct SSEProduction {
    /*@@SSE_ERROR@@*/
    static func decode(_ error: [String: Any]) -> LLMError { streamingProviderError(error) }
}

enum CacheProduction {
    /*@@CACHE_ALLOW@@*/
    /*@@CACHE_AZURE@@*/
    /*@@CACHE_GATE@@*/
    /*@@CACHE_KEY@@*/
    /*@@CACHE_DERIVE@@*/
    /*@@CACHE_HASH@@*/
    static func key(_ messages: [AgentMessage]) -> String {
        derivePromptCacheKey(from: messages)
    }
}

// Preserve the exact VM accessor; shadow only its dependency with an adapter
// forwarding to the real production policy using an explicit isolated suite.
typealias ExtractedPolicy = AutoCompactTurnPolicy
struct SuitePolicy {
    let defaults: UserDefaults
    func isEnabled() -> Bool { ExtractedPolicy.isEnabled(defaults: defaults) }
    func setEnabled(_ enabled: Bool) { ExtractedPolicy.setEnabled(enabled, defaults: defaults) }
}
final class VMFixture {
    let AutoCompactTurnPolicy: SuitePolicy
    var history: [AgentMessage] = []
    var compactCalls = 0
    init(_ defaults: Foundation.UserDefaults) {
        self.AutoCompactTurnPolicy = SuitePolicy(defaults: defaults)
    }
    func compactedAgentHistory() -> [AgentMessage] { history }
    func compactAll() { compactCalls += 1 }
    /*@@ACCESSOR@@*/
}
func menuAction(vm: VMFixture) -> (Bool) -> Void { return /*@@TOGGLE@@*/ }
struct NavTitleKey: Equatable {}
enum SpeedTier: Equatable { case standard, fast, ultrafast }
/*@@TOOLBAR_KEY@@*/
enum NativeMenu { /*@@NATIVE_KEY@@*/ }
/*@@FACTORIES@@*/

var checks = 0
var failures = 0
func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    checks += 1
    if condition() { print("PASS RUNTIME \(name)") }
    else { failures += 1; print("FAIL RUNTIME \(name)") }
}
func reply(_ id: String, parts: [AgentContentPart] = [.text("model")]) -> AgentMessage {
    var m = AgentMessage(role: .assistant, parts: parts)
    m.dbMessageId = id
    return m
}
func run() {
    let suite = "AutoCompactTurnsRegression." + UUID().uuidString
    let otherSuite = "AutoCompactTurnsRegression." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    let other = UserDefaults(suiteName: otherSuite)!
    defer {
        defaults.removePersistentDomain(forName: suite)
        other.removePersistentDomain(forName: otherSuite)
    }
    let key = "autoCompactBefore100Turns"
    let oldKey = "autoCompactOnThreshold"
    expect(AutoCompactTurnPolicy.settingsKey == key, "independent preference key")
    expect(AutoCompactTurnPolicy.triggerTurns == 95, "fixed 95 model replies")
    expect(AutoCompactTurnPolicy.isEnabled(defaults: defaults), "absent defaults ON")
    expect(defaults.object(forKey: key) == nil, "default read does not persist")
    expect(!defaults.bool(forKey: oldKey), "old token preference absent OFF")
    for old in [false, true] {
        defaults.set(old, forKey: oldKey)
        for enabled in [false, true] {
            defaults.set(enabled, forKey: key)
            expect(AutoCompactTurnPolicy.isEnabled(defaults: defaults) == enabled, "new preference ignores old \(old) \(enabled)")
            expect(defaults.bool(forKey: oldKey) == old, "new read preserves old key")
        }
    }
    let a = VMFixture(defaults)
    let b = VMFixture(defaults)
    a.autoCompactBefore100TurnsEnabled = false
    expect(!b.autoCompactBefore100TurnsEnabled, "live cross-VM disable")
    b.autoCompactBefore100TurnsEnabled = true
    expect(a.autoCompactBefore100TurnsEnabled, "live cross-VM enable")
    let action = menuAction(vm: a)
    action(false)
    expect(!b.autoCompactBefore100TurnsEnabled, "settings page writes the latest state")
    action(true)
    expect(b.autoCompactBefore100TurnsEnabled, "settings page can re-enable")
    expect(a.compactCalls == 0, "toggle never compacts immediately")
    expect(AutoCompactTurnPolicy.isEnabled(defaults: UserDefaults(suiteName: suite)!), "reopened suite observes ON")
    expect(AutoCompactTurnPolicy.isEnabled(defaults: other), "other suite remains default ON")
    expect(defaults.bool(forKey: oldKey), "VM setter preserves old preference")
    for enabled in [true, false] {
        expect(toolbarKey(enabled) != toolbarKey(!enabled), "outer key invalidation")
        expect(nativeKey(enabled) != nativeKey(!enabled), "native key invalidation")
        expect(toolbarKey(enabled) == toolbarKey(enabled), "outer key stable")
        expect(nativeKey(enabled) == nativeKey(enabled), "native key stable")
    }
    let tokenPolicy = ContextPolicy(contextWindow: 128_000)
    if case .ok = tokenPolicy.check(estimatedTokens: 1, contextWindow: 128_000) {
        expect(AutoCompactTurnPolicy.shouldCompact(assistantTurns: 95, enabled: true), "low tokens still triggers 95")
    } else { expect(false, "low-token precondition") }
    expect(ContextPolicy.inLoopStep(verdict: .needsCompact, measured: 120_000, rawTokens: 120_000, window: 128_000, canCompact: false, ratio: 1, uncalibratedSendUsed: false) == .sendWithinWindow, "old token budget behavior preserved")
    let converter = ResponsesProduction()
    for n in [0, 94, 95, 99, 100, 104] {
        // One assistant can expand into N real wire model items. This catches
        // the rejected internal assistant-identity counter decisively.
        let messages = [reply("one-provider-reply", parts: (0..<n).map { .text("part-\($0)") })]
        let wire = converter.convertMessagesResponsesAPI(messages)
        expect(wire.count == n, "real converter emits \(n) typeless assistant items")
        let measured = AutoCompactTurnPolicy.countResponsesModelTurns(wire)
        expect(measured == n, "real wire count \(n)")
        expect(converter.modelTurnCount(messages: messages) == n, "actual provider override wire count \(n)")
        expect(AutoCompactTurnPolicy.shouldCompact(assistantTurns: measured, enabled: true) == (n >= 95), "wire threshold \(n)")
        expect(!AutoCompactTurnPolicy.shouldCompact(assistantTurns: measured, enabled: false), "disabled wire threshold \(n)")
    }
    var multi = reply("multi", parts: [.text("part1"), .text("part2")] + (0..<3).map { .toolUse(id: "call_\($0)", name: "shell", input: [:]) })
    multi.reasoningEcho = ReasoningEcho(items: [.openaiReasoning(id: "rs_1", encryptedContent: nil, summary: ["thought"])])
    let outputs = AgentMessage(role: .user, parts: (0..<3).map { .toolResult(id: "call_\($0)", name: "shell", content: "ok", isError: false) })
    let multiWire = converter.convertMessagesResponsesAPI([multi, outputs])
    expect(multiWire.count == 9, "one assistant expands to 6 model items plus 3 outputs")
    expect(AutoCompactTurnPolicy.countResponsesModelTurns(multiWire) == 6, "reasoning texts calls count; outputs do not")
    multi.reasoningEcho = nil
    expect(AutoCompactTurnPolicy.countResponsesModelTurns(converter.convertMessagesResponsesAPI([multi, outputs])) == 6, "synthetic reasoning head counts on actual wire")
    multi.reasoningEcho = ReasoningEcho(items: [.openaiReasoning(id: "rs_1", encryptedContent: nil, summary: []), .openaiReasoning(id: "rs_2", encryptedContent: nil, summary: [])])
    expect(AutoCompactTurnPolicy.countResponsesModelTurns(converter.convertMessagesResponsesAPI([multi, outputs])) == 7, "multiple reasoning items counted separately")
    let orphan = AgentMessage(role: .user, parts: [.toolResult(id: "orphan", name: "shell", content: "ignored", isError: false)])
    let sanitized = converter.convertMessagesResponsesAPI([orphan])
    expect(sanitized.isEmpty, "actual sanitizer removes orphan tool output")
    expect(AutoCompactTurnPolicy.countResponsesModelTurns(sanitized) == 0, "count happens after sanitizer")
    let afterHistory = [reply("kept", parts: [.text("one"), .text("two")])]
    let afterWire = converter.convertMessagesResponsesAPI(afterHistory)
    expect(AutoCompactTurnPolicy.countResponsesModelTurns(afterWire) == 2, "compacted history wire count lowers")
    expect(AutoCompactTurnPolicy.countResponsesModelTurns(converter.convertMessagesResponsesAPI(afterHistory)) == 2, "reconstructed same history recount deterministic")
    expect(AutoCompactTurnPolicy.madeProgress(before: 95, after: 4, markerBefore: nil, markerAfter: "m1"), "first successful marker progresses")
    expect(AutoCompactTurnPolicy.madeProgress(before: 100, after: 94, markerBefore: "m1", markerAfter: "m2"), "new marker under threshold progresses")
    for (before, after, old, new) in [(95, 95, "m1", "m2"), (100, 95, "m1", "m2"), (95, 96, "m1", "m2"), (95, 4, "m1", "m1")] {
        expect(!AutoCompactTurnPolicy.madeProgress(before: before, after: after, markerBefore: old, markerAfter: new), "failed/no progress/still 95 must stop \(before) \(after) \(new)")
    }
    expect(!AutoCompactTurnPolicy.madeProgress(before: 95, after: 0, markerBefore: "m1", markerAfter: nil), "missing marker is never success")
    expect(!AutoCompactTurnPolicy.madeProgress(before: 95, after: 0, markerBefore: nil, markerAfter: nil), "no marker never resets counter")
    /*@@ERROR_ASSERTIONS@@*/
    let symbolicSSE = SSEProduction.decode(["code": "session_turn_limit_exceeded"])
    expect(symbolicSSE.isModelTurnLimit, "code-only SSE survives actual production error parser")
    expect(!symbolicSSE.isFallbackable && !symbolicSSE.isRetryable, "parsed SSE bypasses generic recovery")
    let numericSSE = SSEProduction.decode(["code": 400, "message": "This conversation has reached 100 model turns. Run /compact to continue."])
    expect(numericSSE.isModelTurnLimit, "numeric proxy code survives actual SSE parser")
    expect(!SSEProduction.decode(["code": "quota_exceeded", "message": "daily quota exceeded"]).isModelTurnLimit, "unrelated SSE code is not turn limit")
    expect(!SSEProduction.decode(["message": "unknown failure"]).isModelTurnLimit, "missing SSE code remains generic")
    do {
        try checkStreamCancellation(symbolicSSE)
        expect(false, "parsed symbolic SSE must bypass fallback")
    } catch { expect(true, "parsed symbolic SSE bypasses fallback") }
    /*@@RECOVERY_ASSERTIONS@@*/
    let blockedErrors: [Error] = [exact, ModelTurnPreflightError(count: 95), LLMError.networkError(underlying: exact), LLMError.decodingError(underlying: exact), LLMError.unknown(underlying: exact), CancellationError(), LLMError.cancelled]
    for error in blockedErrors {
        do {
            try checkStreamCancellation(error)
            expect(false, "final gate error must bypass every fallback")
        } catch { expect(true, "final gate error bypasses every fallback") }
    }
    do {
        try checkStreamCancellation(LLMError.providerError(message: "[400] invalid request"))
        expect(true, "generic400 is not mistaken for turn-cap stop")
    } catch { expect(false, "generic400 short-circuit false positive") }
    var chatConverter = ResponsesProduction()
    chatConverter.provider.usesChatCompletionsAPI = true
    expect(chatConverter.modelTurnCount(messages: [multi, outputs]) == 1, "non-Responses conservatively counts assistant messages")
    let kinds = ["reasoning", "function_call", "computer_call", "web_search_call", "file_search_call", "code_interpreter_call", "image_generation_call", "local_shell_call", "shell_call", "custom_tool_call", "mcp_call"]
    for kind in kinds {
        expect(AutoCompactTurnPolicy.countResponsesModelTurns([["type": kind]]) == 1, "model wire kind \(kind)")
        expect(AutoCompactTurnPolicy.countResponsesModelTurns([["type": kind + "_output"]]) == 0, "tool outputs not counted \(kind)")
    }
    expect(AutoCompactTurnPolicy.countResponsesModelTurns([["type": "message", "role": "assistant"], ["role": "assistant"], ["role": "user"], ["role": "system"]]) == 2, "typed and easy assistant messages only")
    let first = AgentMessage(role: .user, parts: [.text("first user request")])
    let base = CacheProduction.key([first])
    expect(base == CacheProduction.key([first, reply("r1")]), "normal cache stable across replies")
    expect(base == CacheProduction.key([first, reply("r1"), AgentMessage(role: .user, parts: [.text("next")])]), "normal cache stable across users")
    let compacted = AgentMessage(role: .user, parts: [.text("summarized prefix")])
    let after = CacheProduction.key([compacted])
    expect(after == CacheProduction.key([compacted, reply("post")]), "summary first-text key remains stable")
    let reopened = AgentMessage(role: .user, parts: compacted.parts)
    expect(after == CacheProduction.key([reopened]), "reopened same history same key")
    expect(base == CacheProduction.key([first]), "failed compact preserves existing key")
    expect(base == CacheProduction.key([first, compacted]), "summary later in history never rotates identity")
    for text in ["[Conversation Summary]", "<summary epoch=\"fake\">", "compactionEpoch: fake"] {
        let ordinary = AgentMessage(role: .user, parts: [.text(text)])
        expect(base == CacheProduction.key([first, ordinary]), "arbitrary user summary text does not override original key")
    }
    expect(CacheProduction.key([]) == CacheProduction.key([]), "empty cache deterministic")
    let toolsOnly = AgentMessage(role: .user, parts: [.toolResult(id: "t", name: "shell", content: "ok", isError: false)])
    expect(CacheProduction.key([toolsOnly]) == CacheProduction.key([toolsOnly, reply("post")]), "no-text structural cache stable")
    expect(CacheProduction.shouldSendPromptCacheKey(for: OpenAIProvider()), "official allowlist preserved")
    expect(!CacheProduction.shouldSendPromptCacheKey(for: OpenAIProvider(customBaseURL: "https://invalid.example")), "plain custom endpoint omits key")
    expect(!CacheProduction.shouldSendPromptCacheKey(for: OpenAIProvider(isAzure: true)), "base allowlist excludes Azure")
    let azure = OpenAIProvider(isAzure: true)
    let custom = OpenAIProvider(customBaseURL: "https://invalid.example")
    for id in ["gpt-5.5", "deployment", "gpt-5.6", "vendor/GPT-6.1-sol"] {
        let shared = id == "gpt-5.6" || id == "vendor/GPT-6.1-sol"
        expect(CacheProduction.sendsPromptCacheKey(for: azure, modelId: id) == shared, "Azure gate \(id)")
        expect(!CacheProduction.sendsPromptCacheKey(for: custom, modelId: id), "custom gate \(id)")
        expect(CacheProduction.sendsPromptCacheKey(for: OpenAIProvider(), modelId: id), "official gate \(id)")
        expect(CacheProduction.promptCacheKey(for: OpenAIProvider(), modelId: id, systemPrompt: "s", messages: [first]) == base, "official conversation key \(id)")
    }
    let prefix = CacheProduction.promptCacheKey(for: azure, modelId: "gpt-5.6", systemPrompt: "s", messages: [first])
    expect(prefix == CacheProduction.promptCacheKey(for: azure, modelId: "gpt-5.6", systemPrompt: "s", messages: [compacted]), "Azure shares system prefix")
    expect(prefix != CacheProduction.promptCacheKey(for: azure, modelId: "gpt-5.6", systemPrompt: "other", messages: [first]), "Azure separates prompts")
    expect(prefix != CacheProduction.promptCacheKey(for: azure, modelId: "gpt-6", systemPrompt: "s", messages: [first]), "Azure separates models")
    expect(CacheProduction.shouldSendPromptCacheKey(for: OpenAIProvider(customBaseURL: "https://invalid.example", forceResponsesAPI: true)), "explicit Responses relay allowlist")
    print("RUNTIME: \(checks - failures)/\(checks) assertions passed")
}
run()
if failures > 0 { exit(1) }
