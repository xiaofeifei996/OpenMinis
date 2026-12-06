// Harness template, NOT a second implementation of prompt rewriting.
// The Python driver injects production declarations byte-for-byte into slots.
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

func AppLocalized(_ key: String, comment: String = "") -> String {
    "localized<\(key)>"
}
struct AppLogger {
    init(category: String) {}
    func warning(_ message: String) {}
}
struct ModelEntry: Equatable, Sendable {
    struct Model: Equatable, Sendable { let id: String }
    let id: String
    var model: Model { Model(id: id) }
}
enum LLMStreamChunk: Sendable {
    case text(String), finished(stopReason: String?), ignored
}
struct LLMMessage: Sendable {
    enum Role: Sendable { case user }
    let role: Role
    let content: String
}
enum OpenCodeChannel {
    static func oneOffSessionId() -> String { "fixture-one-off" }
}
enum FixtureError: LocalizedError {
    case open, stream, assertion(String)
    var errorDescription: String? {
        switch self {
        case .open: return "fixture provider open failure"
        case .stream: return "fixture provider stream failure"
        case .assertion(let message): return message
        }
    }
}
/*@@CONTEXT_MODELS@@*/

enum ChatMessageRole: Equatable { case user, assistant, compactDivider, systemInfo }
enum AssistantBlockKind: Equatable { case text, thinking, tool, info }
struct FixtureAssistantBlock {
    let kind: AssistantBlockKind
    let content: String
}
enum AgentCallback {
    static func isCallbackText(_ text: String) -> Bool {
        text.hasPrefix("<agent_callback ") || text.hasPrefix("<agent_callback>")
    }
}
final class ChatMessage {
    let role: ChatMessageRole
    var content: String
    var blocks: [FixtureAssistantBlock]
    var isQueued: Bool
    var isCompactedHistory: Bool
    var isInternalBridge: Bool
    // Real ChatMessage anchors depend on successful callback parsing, not
    // the cheap prefix test. Keep malformed and parsed envelopes distinct.
    var hasParsedAgentCallback: Bool
    var isUserTurnAnchor: Bool {
        role == .user && !hasParsedAgentCallback && !isQueued && !isCompactedHistory
    }
    init(role: ChatMessageRole, content: String, blocks: [FixtureAssistantBlock] = [],
         isQueued: Bool = false, isCompactedHistory: Bool = false, isInternalBridge: Bool = false,
         hasParsedAgentCallback: Bool = false) {
        self.role = role; self.content = content; self.blocks = blocks
        self.isQueued = isQueued; self.isCompactedHistory = isCompactedHistory
        self.isInternalBridge = isInternalBridge
        self.hasParsedAgentCallback = hasParsedAgentCallback
    }
}
/*@@MESSAGE_CONTEXT@@*/

struct Plan {
    var chunks: [LLMStreamChunk] = []
    var openFails = false
    var streamFails = false
    // Gate before chunk zero or after a particular number of chunks. The
    // continuation deliberately ignores consumer cancellation to test late IO.
    var pauseAfter: Int? = nil
    var pauseOpen = false
}

// The driver changes ONLY the timeout field initializer to this test setting;
// production method bodies remain byte-for-byte copies. Normal tests use 2s,
// deadline tests use 10ms rather than waiting the production 20s per candidate.
@MainActor enum FixtureTiming {
    static var candidateTimeoutNanoseconds: UInt64 = 2_000_000_000
}
@MainActor enum ScriptedProvider {
    static var plans: [String: Plan] = [:]
    static var starts: [String] = []
    static var prompts: [String] = []
    static var gates: [String: CheckedContinuation<Void, Never>] = [:]
    static var openers: Set<String> = []
    static var streams: Set<String> = []
    static var drained: Bool { gates.isEmpty && openers.isEmpty && streams.isEmpty }
    static func callKey(_ id: String, _ attempt: Int) -> String { id + "#" + String(attempt) }
    static func gateKey(_ prefix: String, _ id: String, _ attempt: Int) -> String {
        prefix + id + (attempt == 1 ? "" : ":" + String(attempt))
    }
    static func reset(_ newPlans: [String: Plan]) {
        precondition(drained, "previous test left a held producer")
        plans = newPlans
        starts = []
        prompts = []
    }
    static func release() {
        let pending = Array(gates.values)
        gates.removeAll()
        for gate in pending { gate.resume() }
    }
}
@MainActor enum LLMProviderFactory {
    static func makeProvider(for entry: ModelEntry, sessionId: String?) async throws -> FakeProvider {
        ScriptedProvider.starts.append(entry.id)
        let attempt = ScriptedProvider.starts.filter { $0 == entry.id }.count
        guard let plan = ScriptedProvider.plans[entry.id] else {
            throw FixtureError.assertion("unscripted provider \(entry.id); external IO is forbidden")
        }
        let callKey = ScriptedProvider.callKey(entry.id, attempt)
        ScriptedProvider.openers.insert(callKey)
        defer { ScriptedProvider.openers.remove(callKey) }
        if plan.pauseOpen {
            await withCheckedContinuation {
                ScriptedProvider.gates[ScriptedProvider.gateKey("open:", entry.id, attempt)] = $0
            }
        }
        if plan.openFails { throw FixtureError.open }
        return FakeProvider(id: entry.id, plan: plan, attempt: attempt)
    }
}
@MainActor struct FakeProvider {
    let id: String
    let plan: Plan
    let attempt: Int
    func streamMessage(messages: [LLMMessage], systemPrompt: String,
                       maxTokens: Int, temperature: Double) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        ScriptedProvider.prompts.append(messages.map(\.content).joined())
        return AsyncThrowingStream { continuation in
            Task { @MainActor in
                let callKey = ScriptedProvider.callKey(id, attempt)
                ScriptedProvider.streams.insert(callKey)
                defer { ScriptedProvider.streams.remove(callKey) }
                for position in 0...plan.chunks.count {
                    if plan.pauseAfter == position {
                        await withCheckedContinuation {
                            ScriptedProvider.gates[ScriptedProvider.gateKey("", id, attempt)] = $0
                        }
                    }
                    if position < plan.chunks.count { continuation.yield(plan.chunks[position]) }
                }
                if plan.streamFails { continuation.finish(throwing: FixtureError.stream) }
                else { continuation.finish() }
            }
        }
    }
}

/*@@ERRORS@@*/

@MainActor final class ChatOptimizer {
    static var shared = ChatOptimizer()
    private let logger = AppLogger(category: "fixture")
    var entries: [ModelEntry] = []
    func availableEntries() -> [ModelEntry] { entries }
    /*@@CACHE@@*/
    /*@@IN_FLIGHT@@*/
    /*@@TIMEOUT@@*/
    /*@@COLLECT@@*/
    /*@@CANDIDATE_STREAM@@*/
    var cacheSnapshot: [String: String] {
        rewriteCache.reduce(into: [:]) { $0[$1.key.text] = $1.value }
    }
    var contextCacheSnapshot: [PromptRewriteCacheKey: String] { rewriteCache }
    var isBusy: Bool { !rewriteInFlight.isEmpty }
    /*@@STREAMING@@*/
    /*@@CANDIDATE@@*/
    /*@@INVALIDATE@@*/
    /*@@OPTIMIZE@@*/
}

// Only this boundary test supplies an empty stream, so the real optimize()
// final-accumulator guard is tested independently of candidate validation.
@MainActor final class EmptyResultOptimizer {
    var calls = 0
    func optimizeStreaming(_ text: String, using entry: ModelEntry,
                           context: PromptRewriteContext = .empty,
                           scope: PromptRewriteScope = .empty) -> AsyncThrowingStream<String, Error> {
        calls += 1
        return AsyncThrowingStream { $0.finish() }
    }
    /*@@OPTIMIZE@@*/
}
@MainActor enum MinisToast {
    struct Toast { let text: String; let duration: Double; let systemImage: String }
    static var messages: [Toast] = []
    static func show(_ text: String, duration: Double, systemImage: String) {
        messages.append(Toast(text: text, duration: duration, systemImage: systemImage))
    }
}
@MainActor final class FakeVM {
    var inputText: String { didSet { writes.append(inputText) } }
    var writes: [String] = []
    var sessionId: String? = "session-original"
    var draftId: String? = "draft-original"
    var entry: ModelEntry?
    var messages: [ChatMessage] = []
    init(text: String, entry: ModelEntry?) { inputText = text; self.entry = entry }
    func resolveCurrentEntry() -> ModelEntry? { entry }
}
@MainActor final class ComposerFixture {
    let vm: FakeVM
    var optimizingPrompt = false
    init(vm: FakeVM) { self.vm = vm }
    func run() async { await runOptimizePrompt() }
    /*@@RUN_UI@@*/
}

@MainActor enum Regression {
    static let a = ModelEntry(id: "a")
    static let b = ModelEntry(id: "b")
    static let c = ModelEntry(id: "c")
    static let d = ModelEntry(id: "d")
    static let original = "make a plan"
    static let winner = "Deliver a clear plan."
    static var passed = 0
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw FixtureError.assertion(message) }
    }
    static func pass(_ name: String) {
        passed += 1
        print("PASS runtime: \(name)")
    }
    static func until(_ label: String, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate() {
            if Date() >= deadline { throw FixtureError.assertion("timeout: \(label)") }
            await Task.yield()
        }
    }
    @discardableResult
    static func setup(_ plans: [String: Plan], entries: [ModelEntry] = [],
                      timeout: UInt64 = 2_000_000_000) -> ChatOptimizer {
        ScriptedProvider.reset(plans)
        FixtureTiming.candidateTimeoutNanoseconds = timeout
        MinisToast.messages = []
        let optimizer = ChatOptimizer()
        optimizer.entries = entries
        ChatOptimizer.shared = optimizer
        return optimizer
    }
    static func ui(_ entry: ModelEntry? = a, text: String = original) -> ComposerFixture {
        ComposerFixture(vm: FakeVM(text: text, entry: entry))
    }
    static func collect(_ stream: AsyncThrowingStream<String, Error>) async -> ([String], Error?) {
        var values: [String] = []
        do { for try await value in stream { values.append(value) }; return (values, nil) }
        catch { return (values, error) }
    }
    static func isEmpty(_ error: Error?) -> Bool {
        guard let error = error as? ChatOptimizerError else { return false }
        if case .emptyRewrite = error { return true }; return false
    }
    static func isEcho(_ error: Error?) -> Bool {
        guard let error = error as? ChatOptimizerError else { return false }
        if case .unchangedRewrite = error { return true }; return false
    }
    static func chunks(_ parts: String...) -> Plan { Plan(chunks: parts.map { .text($0) }) }
    static func held(_ fail: Bool = false) -> Plan {
        Plan(chunks: [.text("Deliver "), .text("a clear plan.")], streamFails: fail, pauseAfter: 1)
    }
    static func finish(_ task: Task<Void, Never>, optimizer: ChatOptimizer) async throws {
        ScriptedProvider.release()
        await task.value
        try await until("producer cleanup") { !optimizer.isBusy && ScriptedProvider.drained }
    }

    static func contextTests() async throws {
        do {
            let markerOnly = PromptRewriteContextBuilder.build([
                PromptRewriteSourceMessage(role: .user, text: "[Pasted#1]")])
            let mixed = PromptRewriteContextBuilder.clean("前[Pasted#12]中[Pasted#7]后")
            let attachment = PromptRewriteContextBuilder.clean(
                "前 [attached image: /var/minis/private.png] [image omitted to save context — bytes] 后")
            let repeated = PromptRewriteContextBuilder.clean(
                "保留一<user-attached-files>隐藏A</user-attached-files>中<user-attached-files>隐藏B</user-attached-files>尾")
            let incomplete = PromptRewriteContextBuilder.clean("可见答案<user-attached-files>未闭合私密载荷")
            let reminder = PromptRewriteContextBuilder.clean(
                "答案是42。<system-reminder>隐藏提示</system-reminder>仍保留")
            try check(markerOnly.isEmpty && mixed == "前中后"
                      && attachment == "前   后" && repeated == "保留一中尾"
                      && incomplete == "可见答案" && reminder == "答案是42。仍保留",
                      "single/multiple pasted markers, attachments, repeated blocks, incomplete tails and reminders are safely cleaned")
            pass("pasted and attachment markup is removed while visible text survives")
        }
        do {
            let source = (1...9).map {
                PromptRewriteSourceMessage(role: $0.isMultiple(of: 2) ? .assistant : .user, text: "turn\($0)")
            }
            let turns = PromptRewriteContextBuilder.build(source).turns
            try check(turns.count == 8 && turns.first?.text == "turn2" && turns.last?.text == "turn9"
                      && turns.first?.role == .assistant && turns.last?.role == .user,
                      "eight most recent turns are retained in chronological order with role labels")
            let unicode = String(repeating: "界", count: 1_705)
            let single = PromptRewriteContextBuilder.build([
                PromptRewriteSourceMessage(role: .user, text: unicode)]).turns
            try check(single.count == 1 && single[0].text.count == 1_600
                      && unicode.hasPrefix(single[0].text), "single message limit counts Unicode Characters safely")
            let labels = ["A", "B", "C", "D", "E", "F", "G", "H"]
            let budget = PromptRewriteContextBuilder.build(labels.map {
                PromptRewriteSourceMessage(role: .user, text: String(repeating: $0, count: 1_600))
            }).turns
            try check(budget.reduce(0) { $0 + $1.text.count } == 6_000 && budget.count == 4
                      && budget.first?.text == String(repeating: "E", count: 1_200)
                      && budget.last?.text == String(repeating: "H", count: 1_600),
                      "six-thousand-character budget truncates oldest selected content first")
            pass("8-turn, 1600-character and 6000-character limits are Unicode safe and newest first")
        }
        do {
            let malformedCallback = ChatMessage(role: .user,
                content: "<agent_callback unknown>CALLBACK_SECRET</agent_callback>")
            let parsedCallback = ChatMessage(role: .user,
                content: #"<agent_callback kind="finished" job="fixture-valid">VALID_CALLBACK_SECRET</agent_callback>"#,
                hasParsedAgentCallback: true)
            try check(malformedCallback.isUserTurnAnchor
                      && AgentCallback.isCallbackText(malformedCallback.content)
                      && !parsedCallback.isUserTurnAnchor
                      && AgentCallback.isCallbackText(parsedCallback.content),
                      "malformed callback remains an anchor and needs the adapter's dedicated prefix filter")
            let rows = [
                ChatMessage(role: .user, content: "用户的第一个问题"),
                ChatMessage(role: .assistant, content: "过时标题片段", blocks: [
                    FixtureAssistantBlock(kind: .text, content: "助手真实正文"),
                    FixtureAssistantBlock(kind: .tool, content: "TOOL_SECRET"),
                    FixtureAssistantBlock(kind: .thinking, content: "THINKING_SECRET")]),
                ChatMessage(role: .assistant, content: "TOOL_CONTENT_MUST_NOT_FALLBACK", blocks: [
                    FixtureAssistantBlock(kind: .tool, content: "TOOL_ONLY_SECRET")]),
                malformedCallback,
                parsedCallback,
                ChatMessage(role: .user, content: "[Course correction from the delegating agent] 内部 steer"),
                ChatMessage(role: .user, content: "The delegating agent has sent you a course correction. Read it and continue."),
                ChatMessage(role: .user, content: "[This run was interrupted and has been resumed. Hidden restore notice]"),
                ChatMessage(role: .user, content: "排队未发送", isQueued: true),
                ChatMessage(role: .user, content: "已压缩占位", isCompactedHistory: true),
                ChatMessage(role: .assistant, content: "BRIDGE_SECRET", isInternalBridge: true),
                ChatMessage(role: .systemInfo, content: "SYSTEM_INFO_SECRET"),
                ChatMessage(role: .compactDivider, content: "COMPACT_SECRET"),
                ChatMessage(role: .user, content: "用户答案：42<system-reminder>隐藏内部提醒</system-reminder>")
            ]
            let context = promptRewriteContextSnapshot(from: rows)
            let text = context.turns.map(\.text).joined(separator: "|")
            try check(context.turns.count == 3 && text == "用户的第一个问题|助手真实正文|用户答案：42"
                      && context.turns.map(\.role) == [.user, .assistant, .user]
                      && !["TOOL_SECRET", "THINKING_SECRET", "TOOL_CONTENT_MUST_NOT_FALLBACK",
                           "TOOL_ONLY_SECRET", "CALLBACK_SECRET", "内部 steer", "排队未发送",
                           "已压缩占位", "BRIDGE_SECRET", "SYSTEM_INFO_SECRET", "COMPACT_SECRET"]
                        .contains(where: text.contains),
                      "production ChatMessage adapter filters internal rows and trusts assistant text blocks only")
            pass("real message adapter excludes callbacks, synthetic, queued, compacted and tool-only content")
        }
        do {
            let history = PromptRewriteContextBuilder.build([
                PromptRewriteSourceMessage(role: .user, text: "Earlier question"),
                PromptRewriteSourceMessage(role: .assistant, text: "Use the blue option")])
            let request = PromptRewriteRequestBuilder.userContent(draft: "continue with it", context: history)
            let historyAt = request.range(of: "REFERENCE_HISTORY_JSON:")!.lowerBound
            let draftAt = request.range(of: "CURRENT_DRAFT_JSON:")!.lowerBound
            try check(historyAt < draftAt && request.contains("Earlier question")
                      && request.contains("Use the blue option") && request.contains("\"role\":\"user\"")
                      && request.contains("\"role\":\"assistant\"")
                      && request.components(separatedBy: "continue with it").count == 2
                      && PromptRewriteRequestBuilder.userContent(draft: "raw draft", context: .empty) == "raw draft",
                      "request keeps role-separated history quoted and final draft distinct; empty context is legacy")
            pass("context request carries history as JSON reference data and only rewrites the final draft")
        }
        do {
            let contextA = PromptRewriteContextBuilder.build([.init(role: .user, text: "Earlier detail A")])
            let contextB = PromptRewriteContextBuilder.build([.init(role: .user, text: "Earlier detail B")])
            let scopeA = PromptRewriteScope(sessionId: "s1", draftId: "d1")
            let scopeB = PromptRewriteScope(sessionId: "s2", draftId: "d2")
            let optimizer = setup([a.id: chunks(winner), b.id: chunks(winner)], entries: [b])
            let first = try await optimizer.optimize(original, using: a, context: contextA, scope: scopeA)
            let hit = try await optimizer.optimize(original, using: a, context: contextA, scope: scopeA)
            _ = try await optimizer.optimize(original, using: a, context: contextA, scope: scopeB)
            _ = try await optimizer.optimize(original, using: a, context: contextB, scope: scopeA)
            _ = try await optimizer.optimize(original, using: b, context: contextA, scope: scopeA)
            try check(first == winner && hit == winner && ScriptedProvider.starts == [a.id, a.id, a.id, b.id]
                      && optimizer.contextCacheSnapshot.count == 4,
                      "same snapshot hits cache; different scope, context or model never shares cached output")
            try check(ScriptedProvider.prompts.count == 4
                      && ScriptedProvider.prompts[0].contains("Earlier detail A")
                      && ScriptedProvider.prompts[0].contains("CURRENT_DRAFT_JSON:\n\"make a plan\""),
                      "actual provider receives bounded history followed by final draft")
            optimizer.invalidateRewriteCache(for: original)
            try check(optimizer.contextCacheSnapshot.isEmpty, "legacy invalidate clears all scoped variants")
            pass("cache isolates full context, session/draft scope and selected model")
        }
        do {
            let contextA = PromptRewriteContextBuilder.build([.init(role: .user, text: "context A")])
            let contextB = PromptRewriteContextBuilder.build([.init(role: .assistant, text: "context B")])
            let scopeA = PromptRewriteScope(sessionId: "s1", draftId: "d1")
            let scopeB = PromptRewriteScope(sessionId: "s2", draftId: "d2")
            let optimizer = setup([a.id: held(), b.id: held()])
            let owner = Task { try await optimizer.optimize(original, using: a, context: contextA, scope: scopeA) }
            try await until("context owner gate") { ScriptedProvider.gates[a.id] != nil }
            let otherScope = Task { try await optimizer.optimize(original, using: a, context: contextA, scope: scopeB) }
            try await until("scope-separated gate") { ScriptedProvider.gates["a:2"] != nil }
            let otherContext = Task { try await optimizer.optimize(original, using: a, context: contextB, scope: scopeA) }
            try await until("context-separated gate") { ScriptedProvider.gates["a:3"] != nil }
            let otherModel = Task { try await optimizer.optimize(original, using: b, context: contextA, scope: scopeA) }
            try await until("model-separated gate") { ScriptedProvider.gates[b.id] != nil }
            let duplicate = Task { try await optimizer.optimize(original, using: a, context: contextA, scope: scopeA) }
            try await Task.sleep(nanoseconds: 20_000_000)
            try check(ScriptedProvider.starts == [a.id, a.id, a.id, b.id],
                      "different keys are independent; identical bounded snapshot deduplicates")
            ScriptedProvider.release()
            let results = [try await owner.value, try await otherScope.value,
                           try await otherContext.value, try await otherModel.value, try await duplicate.value]
            try await until("independent context request cleanup") { ScriptedProvider.drained && !optimizer.isBusy }
            try check(results == [winner, winner, winner, winner, winner], "scoped requests return complete results")
            pass("in-flight work isolates context/scope/model while identical snapshots deduplicate")
        }
        do {
            let context = PromptRewriteContextBuilder.build([.init(role: .user, text: "sensitive reference")])
            let optimizer = setup([a.id: Plan(openFails: true), b.id: chunks(winner)], entries: [b])
            let (_, error) = await collect(optimizer.optimizeStreaming(original, using: a, context: context,
                scope: PromptRewriteScope(sessionId: "s", draftId: "d")))
            try check(error != nil && ScriptedProvider.starts == [a.id],
                      "history request must never cross-fallback to another configured provider")
            pass("context-bearing failure stays on the currently selected model only")
        }
        for failure in [false, true] {
            let optimizer = setup([a.id: held(failure)])
            let composer = ui()
            let row = ChatMessage(role: .assistant, content: "initial visible prose")
            composer.vm.messages = [row]
            let task = Task { await composer.run() }
            try await until("context mutation gate") { ScriptedProvider.gates[a.id] != nil }
            row.content = "assistant streamed newer prose"
            try await finish(task, optimizer: optimizer)
            try check(composer.vm.writes.isEmpty && composer.vm.inputText == original
                      && MinisToast.messages.isEmpty && !composer.optimizingPrompt,
                      "changed bounded context suppresses old output and old error toast")
            pass("context mutation rejects stale \(failure ? "error toast" : "success refill") through production UI")
        }
    }

    static func backendTests() async throws {
        do {
            let optimizer = setup([a.id: Plan(chunks: [
                .ignored, .text(" \nDeliver "), .text(""), .text("a clear "), .text("plan.\n ")])])
            let (values, error) = await collect(optimizer.optimizeStreaming("  \(original)\n", using: a))
            try check(error == nil && values == [winner], "multi-delta stream must yield ONE canonical complete winner, not raw deltas")
            try check(optimizer.cacheSnapshot[original] == winner && ScriptedProvider.prompts == [original],
                      "canonical winner cache and trimmed provider input")
            pass("production streaming joins multiple deltas, ignores metadata/empty chunks, yields canonical winner once")
        }
        do {
            let optimizer = setup([a.id: chunks("Deliver ", "a clear ", "plan.")])
            let result = try await optimizer.optimize(original, using: a)
            try check(result == winner, "optimize() must return the complete multi-delta rewrite")
            pass("production optimize returns full multi-delta result")
        }
        do {
            let optimizer = setup([a.id: Plan(chunks: [.ignored, .text(""), .text(" \n\t")])])
            let (values, error) = await collect(optimizer.optimizeStreaming(original, using: a))
            try check(values.isEmpty && isEmpty(error) && optimizer.cacheSnapshot.isEmpty,
                      "empty/metadata-only output must fail emptyRewrite, not cache or emit")
            pass("empty candidate throws emptyRewrite without output/cache")
        }
        do {
            let optimizer = setup([a.id: chunks(" ", "\n"), b.id: chunks(winner)], entries: [a, b])
            let (values, error) = await collect(optimizer.optimizeStreaming(original, using: a))
            try check(error == nil && values == [winner] && ScriptedProvider.starts == [a.id, b.id],
                      "empty first candidate should be discarded before valid fallback")
            pass("empty candidate falls back without leaking whitespace")
        }
        do {
            let optimizer = setup([a.id: chunks(" make ", "a plan\n"), b.id: chunks("Deliver ", "a clear plan.")], entries: [a, a, b, b, c])
            let (values, error) = await collect(optimizer.optimizeStreaming(original, using: a))
            try check(error == nil && values == [winner] && ScriptedProvider.starts == [a.id, b.id],
                      "echo fallback must discard echoed deltas, deduplicate and stop after winner")
            pass("echo falls back to complete winner without concatenation or duplicate requests")
        }
        do {
            let optimizer = setup([a.id: chunks(original), b.id: chunks(" \(original) "), c.id: chunks(original), d.id: chunks(winner)],
                                  entries: [a, b, b, c, d])
            let (values, error) = await collect(optimizer.optimizeStreaming(original, using: a))
            try check(values.isEmpty && isEcho(error) && optimizer.cacheSnapshot.isEmpty,
                      "all echoes, INCLUDING last candidate, must throw unchangedRewrite")
            try check(ScriptedProvider.starts == [a.id, b.id, c.id], "fallback must stay bounded to three unique candidates")
            pass("all-echo final candidate fails unchangedRewrite; no fourth request/cache/output")
        }
        do {
            let optimizer = setup([a.id: Plan(openFails: true), b.id: chunks(winner)], entries: [b])
            let result = try await optimizer.optimize(original, using: a)
            try check(result == winner && ScriptedProvider.starts == [a.id, b.id], "factory error must fall back")
            pass("provider construction error falls back through production candidate helper")
        }
        do {
            let optimizer = setup([a.id: Plan(chunks: [.text("BROKEN partial")], streamFails: true),
                                   b.id: chunks("Deliver ", "a clear plan.")], entries: [b])
            let (values, error) = await collect(optimizer.optimizeStreaming(original, using: a))
            try check(error == nil && values == [winner] && ScriptedProvider.starts == [a.id, b.id],
                      "partial failed candidate must not contaminate successful fallback")
            pass("mid-stream candidate error discards partial output before valid fallback")
        }
        do {
            let optimizer = setup([a.id: Plan(openFails: true), b.id: Plan(streamFails: true)], entries: [b])
            let (values, error) = await collect(optimizer.optimizeStreaming(original, using: a))
            guard let failure = error as? FixtureError, case .stream = failure else {
                throw FixtureError.assertion("all-failed candidates must surface final provider error")
            }
            try check(values.isEmpty && optimizer.cacheSnapshot.isEmpty, "failed candidates cannot emit/cache")
            pass("all candidate errors preserve error and never emit/cache a partial result")
        }
        do {
            let optimizer = setup([a.id: chunks(" \(winner)\n")])
            let first = try await optimizer.optimize(original, using: a)
            let (cached, error) = await collect(optimizer.optimizeStreaming("  \(original)\n", using: a))
            let convenience = try await optimizer.optimize("\n\(original) ", using: a)
            try check(first == winner && error == nil && cached == [winner] && convenience == winner
                      && ScriptedProvider.starts == [a.id], "cache hit must replay canonical result once without request")
            optimizer.invalidateRewriteCache(for: " \(original) ")
            ScriptedProvider.plans[a.id] = chunks("New complete rewrite.")
            let refreshed = try await optimizer.optimize(original, using: a)
            try check(refreshed == "New complete rewrite." && ScriptedProvider.starts == [a.id, a.id],
                      "production cache invalidation must permit one fresh request")
            pass("trimmed-key cache replays one complete result without IO; invalidation refreshes")
        }
        do {
            let optimizer = setup([a.id: chunks(""), b.id: chunks("\n"), c.id: chunks(" "), d.id: chunks(winner)], entries: [b, c, d])
            let (values, error) = await collect(optimizer.optimizeStreaming(original, using: a))
            try check(values.isEmpty && isEmpty(error) && ScriptedProvider.starts == [a.id, b.id, c.id],
                      "empty fallback cannot run fourth candidate")
            pass("all-empty fallback remains bounded to three candidates")
        }
        do {
            let optimizer = EmptyResultOptimizer()
            do {
                _ = try await optimizer.optimize(original, using: a)
                throw FixtureError.assertion("empty final accumulator silently returned original")
            } catch {
                try check(isEmpty(error), "optimize() itself must throw emptyRewrite on an empty completed stream")
            }
            try check(optimizer.calls == 1, "empty-stream boundary must execute production optimize")
            pass("production optimize final empty accumulator independently throws emptyRewrite")
        }
        do {
            let optimizer = EmptyResultOptimizer()
            let blank = " \n\t"
            let result = try await optimizer.optimize(blank, using: a)
            try check(result == blank && optimizer.calls == 0, "blank optimize input must not open a stream")
            pass("blank optimize input keeps existing no-request behavior")
        }
        do {
            let optimizer = setup([a.id: held()])
            let first = Task { try await optimizer.optimize(original, using: a) }
            try await until("first rewrite gate") { ScriptedProvider.gates[a.id] != nil }
            let second = Task { try await optimizer.optimize(" \(original)\n", using: a) }
            await Task.yield()
            ScriptedProvider.release()
            let one = try await first.value
            let two = try await second.value
            try check(one == winner && two == winner && ScriptedProvider.starts == [a.id],
                      "concurrent same-key rewrites must replay a complete winner, not duplicate request")
            pass("concurrent normalized-key calls share a complete cached winner without duplicate provider calls")
        }
    }

    static func deadlineAndCancellationTests() async throws {
        do {
            // The raw fake stream deliberately remains open AFTER .finished.
            // Completion must be driven by the protocol signal, not transport EOF.
            let optimizer = setup([a.id: Plan(chunks: [
                .text("Deliver "), .text("a clear plan."), .finished(stopReason: "stop")], pauseAfter: 3)])
            let composer = ui()
            let task = Task { await composer.run() }
            try await until("finished-event raw stream gate") { ScriptedProvider.gates[a.id] != nil }
            try await until("explicit terminal result without EOF") { !optimizer.isBusy && !composer.optimizingPrompt }
            await task.value
            try check(composer.vm.writes == [winner] && optimizer.cacheSnapshot[original] == winner
                      && ScriptedProvider.starts == [a.id] && MinisToast.messages.isEmpty,
                      "finished signal must apply full result immediately without waiting for raw continuation.finish")
            ScriptedProvider.release()
            try await until("finished-event late raw cleanup") { ScriptedProvider.drained }
            pass("explicit .finished completes real UI/backend rewrite while raw fake stream remains open")
        }
        for phase in ["opener", "partial stream"] {
            let plan = phase == "opener" ? Plan(pauseOpen: true) : held()
            let optimizer = setup([a.id: plan, b.id: chunks(winner)], entries: [b], timeout: 10_000_000)
            let task = Task { await collect(optimizer.optimizeStreaming(original, using: a)) }
            let gate = phase == "opener" ? "open:" + a.id : a.id
            try await until("deadline \(phase) gate") { ScriptedProvider.gates[gate] != nil }
            // Must complete WITHOUT releasing the uncooperative producer. A
            // structured task-group join would hang until this test's timeout.
            try await until("bounded \(phase) fallback") { !optimizer.isBusy }
            let (values, error) = await task.value
            try check(error == nil && values == [winner] && ScriptedProvider.starts == [a.id, b.id]
                      && optimizer.cacheSnapshot[original] == winner,
                      "\(phase) deadline must fall back without leaking partial data or joining held producer")
            ScriptedProvider.release()
            try await until("late \(phase) cleanup") { ScriptedProvider.drained }
            try check(optimizer.cacheSnapshot[original] == winner && ScriptedProvider.starts == [a.id, b.id],
                      "late timed-out \(phase) cannot replace cache or start another fallback")
            pass("10ms deadline covers \(phase); fallback completes before late IO returns and stays canonical")
        }
        do {
            let optimizer = setup([a.id: Plan(pauseOpen: true)], timeout: 10_000_000)
            let composer = ui()
            let task = Task { await composer.run() }
            try await until("only-candidate timeout opener") { ScriptedProvider.gates["open:" + a.id] != nil }
            try await until("timeout clears UI busy state") { !composer.optimizingPrompt && !optimizer.isBusy }
            await task.value
            try check(composer.vm.inputText == original && composer.vm.writes.isEmpty
                      && MinisToast.messages.count == 1 && optimizer.cacheSnapshot.isEmpty,
                      "exhausted deadline must release UI spinner, preserve input and show failure")
            ScriptedProvider.release()
            try await until("timed-out opener drain") { ScriptedProvider.drained }
            try check(composer.vm.writes.isEmpty && optimizer.cacheSnapshot.isEmpty, "late opener cannot cache/apply")
            pass("exhausted opener deadline clears UI spinner, preserves original and shows error")
        }
        for phase in ["opener", "partial stream"] {
            let plan = phase == "opener" ? Plan(pauseOpen: true) : held()
            let optimizer = setup([a.id: plan, b.id: chunks("Must not request fallback.")], entries: [b])
            let task = Task { await collect(optimizer.optimizeStreaming(original, using: a)) }
            let gate = phase == "opener" ? "open:" + a.id : a.id
            try await until("cancel \(phase) gate") { ScriptedProvider.gates[gate] != nil }
            task.cancel()
            let (values, _) = await task.value
            try await until("cancel \(phase) clears in-flight") { !optimizer.isBusy }
            try check(values.isEmpty && optimizer.cacheSnapshot.isEmpty && ScriptedProvider.starts == [a.id],
                      "cancellation during \(phase) must not emit partial data, cache or invoke fallback")
            ScriptedProvider.release()
            try await until("canceled \(phase) late IO drain") { ScriptedProvider.drained }
            try check(optimizer.cacheSnapshot.isEmpty && ScriptedProvider.starts == [a.id],
                      "canceled late \(phase) must still neither cache nor fall back")
            ScriptedProvider.plans[a.id] = chunks(winner)
            let retry = try await optimizer.optimize(original, using: a)
            try check(retry == winner && ScriptedProvider.starts == [a.id, a.id],
                      "cancellation must clear in-flight key so same input can be retried")
            pass("canceled \(phase) never falls back/caches, rejects late IO and permits fresh same-key retry")
        }
        do {
            let optimizer = setup([a.id: held()])
            let owner = Task { try await optimizer.optimize(original, using: a) }
            try await until("dedup owner gate") { ScriptedProvider.gates[a.id] != nil }
            let duplicate = Task { await collect(optimizer.optimizeStreaming(original, using: a)) }
            try await Task.sleep(nanoseconds: 20_000_000)
            duplicate.cancel()
            let (values, _) = await duplicate.value
            try check(values.isEmpty && ScriptedProvider.starts == [a.id]
                      && optimizer.cacheSnapshot.isEmpty && optimizer.isBusy,
                      "canceling duplicate must not start fallback, cache or clear owner's in-flight key")
            ScriptedProvider.release()
            let result = try await owner.value
            try await until("dedup producer cleanup") { ScriptedProvider.drained && !optimizer.isBusy }
            try check(result == winner && optimizer.cacheSnapshot[original] == winner
                      && ScriptedProvider.starts == [a.id], "duplicate cancellation must leave owner success intact")
            pass("canceling a duplicate waiter never cancels or clears the active owner's rewrite")
        }
    }

    static func uiTests() async throws {
        do {
            setup([:])
            let composer = ui(nil)
            await composer.run()
            try check(composer.vm.inputText == original && composer.vm.writes.isEmpty
                      && ScriptedProvider.starts.isEmpty && !composer.optimizingPrompt,
                      "missing model must not run a provider, write text or leave spinner active")
            try check(MinisToast.messages.count == 1
                      && MinisToast.messages[0].text == AppLocalized("No model selected")
                      && MinisToast.messages[0].duration > 0 && !MinisToast.messages[0].systemImage.isEmpty,
                      "missing model must show a visible localized toast")
            pass("no active entry shows existing localized visible toast without a provider request")
        }
        do {
            setup([:])
            let composer = ui(text: " \n\t")
            await composer.run()
            try check(composer.vm.writes.isEmpty && MinisToast.messages.isEmpty
                      && ScriptedProvider.starts.isEmpty && !composer.optimizingPrompt,
                      "blank composer must return without toast, writes or provider request")
            pass("blank composer is a no-op")
        }
        do {
            let optimizer = setup([a.id: held()])
            let composer = ui(text: " \(original)\n")
            let task = Task { await composer.run() }
            try await until("multi-delta UI gate") { ScriptedProvider.gates[a.id] != nil }
            try check(composer.optimizingPrompt && composer.vm.writes.isEmpty
                      && composer.vm.inputText == " \(original)\n", "partial candidate must not touch input while spinner is active")
            try await finish(task, optimizer: optimizer)
            try check(composer.vm.inputText == winner && composer.vm.writes == [winner]
                      && !composer.optimizingPrompt && MinisToast.messages.isEmpty,
                      "OLD BUG: first delta/self-write must not truncate result; apply COMPLETE winner exactly ONCE")
            try check(ScriptedProvider.prompts == [original], "original captured text must be sent to provider")
            pass("actual runOptimizePrompt applies complete multi-delta result exactly once; old first-delta bug fails")
        }
        do {
            let optimizer = setup([a.id: held()])
            let composer = ui()
            let task = Task { await composer.run() }
            try await until("manual edit gate") { ScriptedProvider.gates[a.id] != nil }
            composer.vm.inputText = "User edited this while waiting."
            try await finish(task, optimizer: optimizer)
            try check(composer.vm.inputText == "User edited this while waiting."
                      && composer.vm.writes == ["User edited this while waiting."]
                      && !composer.optimizingPrompt && MinisToast.messages.isEmpty,
                      "manual edit during await must be preserved without optimizer write")
            pass("manual edit during rewrite is preserved")
        }
        // Each context dimension changes independently while the text remains
        // identical, proving that the old input-only guard is insufficient.
        for dimension in ["session", "draft", "model", "missing model"] {
            let optimizer = setup([a.id: held()])
            let composer = ui()
            let task = Task { await composer.run() }
            try await until("\(dimension) switch gate") { ScriptedProvider.gates[a.id] != nil }
            switch dimension {
            case "session": composer.vm.sessionId = "other-session"
            case "draft": composer.vm.draftId = "other-draft"
            case "model": composer.vm.entry = b
            default: composer.vm.entry = nil
            }
            try await finish(task, optimizer: optimizer)
            try check(composer.vm.inputText == original && composer.vm.writes.isEmpty
                      && !composer.optimizingPrompt && MinisToast.messages.isEmpty,
                      "\(dimension) switch must suppress stale result despite unchanged input")
            try check(ScriptedProvider.starts == [a.id], "captured entry must remain original request's model")
            pass("\(dimension) switch independently blocks a stale rewrite with identical input")
        }
        do {
            let optimizer = setup([a.id: held()])
            let composer = ui()
            let task = Task { await composer.run() }
            try await until("reentrant tap gate") { ScriptedProvider.gates[a.id] != nil }
            await composer.run()
            try check(composer.optimizingPrompt && ScriptedProvider.starts == [a.id]
                      && composer.vm.writes.isEmpty, "reentrant call must return without clearing owner busy state")
            try await finish(task, optimizer: optimizer)
            try check(composer.vm.writes == [winner] && !composer.optimizingPrompt,
                      "reentrant double tap must produce exactly one final assignment")
            pass("reentrant double tap starts one request, retains spinner owner, applies once")
        }
        do {
            setup([a.id: Plan(openFails: true)])
            let composer = ui()
            await composer.run()
            try check(composer.vm.inputText == original && composer.vm.writes.isEmpty
                      && !composer.optimizingPrompt && MinisToast.messages.count == 1,
                      "provider failure must preserve original and show one failure toast")
            pass("provider failure preserves original, clears busy state and shows error")
        }
        do {
            setup([a.id: chunks(original), b.id: chunks(original), c.id: chunks(original)], entries: [b, c])
            let composer = ui()
            await composer.run()
            try check(composer.vm.inputText == original && composer.vm.writes.isEmpty
                      && !composer.optimizingPrompt && MinisToast.messages.count == 1
                      && MinisToast.messages[0].text == AppLocalized("The model did not change the prompt. Try another model."),
                      "all-echo failure must preserve original with specific localized unchanged-rewrite toast")
            pass("all-echo UI failure preserves original and displays localized unchangedRewrite error")
        }
        do {
            setup([a.id: chunks(" ", "\n")])
            let composer = ui()
            await composer.run()
            try check(composer.vm.inputText == original && composer.vm.writes.isEmpty
                      && !composer.optimizingPrompt && MinisToast.messages.count == 1
                      && MinisToast.messages[0].text == AppLocalized("The rewrite returned nothing."),
                      "empty rewrite must not replace original and must show localized error")
            pass("empty UI rewrite preserves original and surfaces localized emptyRewrite error")
        }
        do {
            let optimizer = setup([a.id: held()])
            let composer = ui()
            let task = Task { await composer.run() }
            try await until("cancellation gate") { ScriptedProvider.gates[a.id] != nil }
            task.cancel()
            try await finish(task, optimizer: optimizer)
            try check(task.isCancelled && composer.vm.inputText == original && composer.vm.writes.isEmpty
                      && !composer.optimizingPrompt && MinisToast.messages.isEmpty,
                      "canceled consumer must never apply late producer result or toast")
            pass("task cancellation preserves original and suppresses late noncooperative provider result/toast")
        }
        do {
            let optimizer = setup([a.id: Plan(chunks: [.text("partial")], streamFails: true, pauseAfter: 1)])
            let composer = ui()
            let task = Task { await composer.run() }
            try await until("stale failure session gate") { ScriptedProvider.gates[a.id] != nil }
            composer.vm.sessionId = "new-session"
            try await finish(task, optimizer: optimizer)
            try check(composer.vm.writes.isEmpty && composer.vm.inputText == original
                      && !composer.optimizingPrompt && MinisToast.messages.isEmpty,
                      "stale failure cannot toast or write into another session")
            pass("session switch also suppresses stale failure toast")
        }
        do {
            let optimizer = setup([a.id: Plan(chunks: [.text("partial")], streamFails: true, pauseAfter: 1)])
            let composer = ui()
            let task = Task { await composer.run() }
            try await until("stale failure edit gate") { ScriptedProvider.gates[a.id] != nil }
            composer.vm.inputText = "User's new draft"
            try await finish(task, optimizer: optimizer)
            try check(composer.vm.writes == ["User's new draft"] && composer.vm.inputText == "User's new draft"
                      && !composer.optimizingPrompt && MinisToast.messages.isEmpty,
                      "manual edit also suppresses stale failure toast")
            pass("manual edit remains intact on later provider failure without stale toast")
        }
    }

    static func run() async throws {
        try await backendTests()
        try await deadlineAndCancellationTests()
        try await uiTests()
        try await contextTests()
        try check(ScriptedProvider.drained, "all provider gates/openers/streams must be drained")
        print("SUMMARY runtime: \(passed) PASS, 0 FAIL (actual extracted Swift; no external requests)")
    }
}

@main struct PromptRewriteRegressionMain {
    @MainActor static func main() async {
        do { try await Regression.run() }
        catch {
            ScriptedProvider.release()
            print("FAIL runtime: \(error.localizedDescription)")
            print("SUMMARY runtime: \(Regression.passed) PASS, 1 FAIL")
            exit(1)
        }
    }
}
