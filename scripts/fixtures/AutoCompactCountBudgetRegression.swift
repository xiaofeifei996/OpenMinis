// All behavioral helpers and message types are extracted from production.
// Only external environment (logger/model capabilities) is adapted by runner.
var checks = 0
var failures = 0
func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    checks += 1
    if condition() { print("PASS \(name)") }
    else { failures += 1; print("FAIL \(name)") }
}
func user(_ text: String, _ id: String = UUID().uuidString) -> AgentMessage {
    var m = AgentMessage(role: .user, parts: [.text(text)])
    m.dbMessageId = id
    return m
}
func calls(_ n: Int, _ id: String = "calls") -> AgentMessage {
    var m = AgentMessage(role: .assistant, parts: (0..<n).map {
        .toolUse(id: "call_\($0)|fc_\($0)", name: "shell", input: ["command": "echo \($0)"])
    })
    m.dbMessageId = id
    return m
}
func results(_ n: Int, _ id: String = "results") -> AgentMessage {
    var m = AgentMessage(role: .user, parts: (0..<n).map {
        .toolResult(id: "call_\($0)", name: "shell", content: "unabridged-output-\($0)", isError: false)
    })
    m.dbMessageId = id
    return m
}
func marker(_ anchor: String, summary: String = "covered history", id: String = "marker") -> CompactMarker {
    CompactMarker(id: id, sessionId: "session", summary: summary, firstKeptSortOrder: 0,
        compactedCount: 3, createdAt: Date(timeIntervalSince1970: 0), uiBoundarySortOrder: nil,
        boundaryMessageId: nil, firstKeptMessageId: nil, lastCompactedMessageId: anchor, version: 2)
}
let converter = ResponsesProduction()
func count(_ messages: [AgentMessage]) -> Int { converter.modelTurnCount(messages: messages) }
func literal(_ messages: [AgentMessage], _ value: String) -> Bool {
    messages.contains { m in m.parts.contains { if case .text(let t) = $0 { return t == value }; return false } }
}
func output(_ messages: [AgentMessage], _ value: String) -> Bool {
    messages.contains { m in m.parts.contains {
        if case .toolResult(_, _, let t, _, _, _, _, _, _) = $0 { return t == value }; return false
    } }
}
func effective(_ history: [AgentMessage], _ mark: CompactMarker?, _ cache: inout [String: Int],
               scope: String = "s|m|credential|window", counter: (([AgentMessage]) -> Int)? = count,
               emptyWarmup: Bool = false, tokenDrop: Bool = false) -> [AgentMessage] {
    let helpers = AIChatViewModel.EffectiveHistoryHelpers(
        walkBack: { anchor, turns, cap in
            if emptyWarmup {
                return AIChatViewModel.WalkBackResult(priorIdx: nil, userTextTurnsFound: 0,
                    messageCount: 0, stopReason: "reachedStart")
            }
            return AIChatViewModel.walkBackUserTurnsBounded(in: history, anchorIdx: anchor,
                maxUserTextTurns: turns, maxMessages: cap)
        },
        nthFromLastUserText: { AIChatViewModel.indexOfNthFromLastUserText($0, upToIncluding: history.count - 1, in: history) },
        trimWarmUp: { warm, _, _ in (kept: tokenDrop ? [] : warm, decided: true) },
        countBudgetKey: { scope + "|" + $0 }, modelTurnCounter: counter)
    return AIChatViewModel.effectiveHistory(history, marker: mark, warmUpDrop: &cache, helpers: helpers)
}
func run() {
    let request = user("KEEP THIS CURRENT REQUEST VERBATIM", "request")
    let dense = [request, calls(95), results(95)]
    let denseWireCount = count(dense)
    expect(denseWireCount == 96, "95 calls plus real converter reasoning head")
    // The actual Responses converter also inserts one reasoning head per
    // tool-calling assistant message. n wire items therefore means n-1 calls.
    for n in [80, 94, 95] {
        let h = [request, calls(n - 1), results(n - 1)]
        expect(count(h) == n, "actual provider flattened count \(n)")
        expect(AutoCompactTurnPolicy.shouldCompact(assistantTurns: count(h), enabled: true) == (n >= 95), "threshold \(n)")
    }
    let fit = CompactionCountBudget.fit(warmUp: dense, rest: [], summaryText: "SUMMARY",
        pinnedRequest: request, count: count)
    expect(fit.dropped == 3 && fit.after == 0 && literal(fit.kept, "KEEP THIS CURRENT REQUEST VERBATIM"), "single dense tool round safely shrinks")
    // Target is 80, not merely 94/95; legal cut at the next real user.
    let old = [user("old"), AgentMessage(role: .assistant, parts: [.text("one assistant item")])]
    let tail = [user("next"), calls(94, "many"), results(94, "many-results")]
    let headroom = CompactionCountBudget.fit(warmUp: old + tail, rest: [], summaryText: "S", pinnedRequest: nil, count: count)
    expect(headroom.after <= 80, "80 headroom target")
    let rest = [calls(1, "suffix-call"), results(1, "suffix-result")]
    let injected = CompactionCountBudget.history(warmUp: [], rest: rest, summaryText: "SUMMARY")
    expect(output(injected, "unabridged-output-0"), "summary-injected rest output preserved")
    if case .text(let t) = injected[1].parts.last! { expect(t == "SUMMARY", "summary follows tool output") }
    else { expect(false, "summary follows tool output") }
    for pair in [("call_x|fc_y", "call_x"), ("call_x", "call_x|fc_y"), ("toolu_1", "toolu_1")] {
        let call = AgentMessage(role: .assistant, parts: [.toolUse(id: pair.0, name: "shell", input: [:])])
        let result = AgentMessage(role: .user, parts: [.toolResult(id: pair.1, name: "shell", content: "UNSUMMARIZED", isError: false)])
        let safe = CompactionCountBudget.safeCut([call][...], remaining: [result])
        let name = pair.0.contains("|") ? "mixed combined call bare result" : (pair.1.contains("|") ? "mixed bare call combined result" : "fallback bare pairing")
        expect(!safe, name)
        let fitted = CompactionCountBudget.fit(warmUp: [request, call], rest: [result], summaryText: "S", pinnedRequest: request, count: { _ in 100 })
        let sent = AIChatViewModel.dropOrphanedToolParts(CompactionCountBudget.history(warmUp: fitted.kept, rest: [result], summaryText: "S"), logger: AppLogger())
        expect(output(sent, "UNSUMMARIZED"), "suffix tools survive outgoing repair \(name)")
    }
    var cache: [String: Int] = [:]
    for note in ["<system-reminder>keep working</system-reminder>", "<agent_callback job=\"1\">done</agent_callback>"] {
        cache = [:]
        let h = dense + [user(note)]
        let first = effective(h, marker("results"), &cache)
        expect(literal(first, "KEEP THIS CURRENT REQUEST VERBATIM"), note.hasPrefix("<system") ? "reminder pin literal" : "callback pin literal")
        let replay = effective(h, marker("results"), &cache, counter: nil)
        expect(literal(replay, "KEEP THIS CURRENT REQUEST VERBATIM") && count(replay) == count(first), "no counter frozen cache replay")
        let next = effective(h + [user("NEW REAL REQUEST")], marker("results"), &cache)
        expect(literal(next, "NEW REAL REQUEST") && !literal(next, "KEEP THIS CURRENT REQUEST VERBATIM"), "next real user changes pin")
    }
    cache = [:]
    let crossAnchor = effective(dense, marker("calls"), &cache, tokenDrop: true)
    let crossSent = AIChatViewModel.dropOrphanedToolParts(crossAnchor, logger: AppLogger())
    expect(output(crossSent, "unabridged-output-94") && count(crossSent) == denseWireCount, "token prune cannot erase unsummarized suffix result")
    cache = [:]
    _ = effective(dense, marker("results"), &cache)
    var newProjection = dense
    newProjection[0] = user("REPLACED WARMUP IDENTITY", "request")
    let unmatchedProjection = effective(newProjection, marker("results"), &cache, counter: nil)
    expect(count(unmatchedProjection) == denseWireCount, "relative cut never replays on new warmup projection")
    cache = [:]
    let zero = effective(dense, marker("results"), &cache, emptyWarmup: true)
    expect(literal(zero, "KEEP THIS CURRENT REQUEST VERBATIM") && count(zero) == 0, "empty warmup still pins real user")
    for invalid in [marker("missing"), marker("results", summary: "   ")] {
        let original = effective(dense, invalid, &cache)
        expect(count(original) == denseWireCount && literal(original, "KEEP THIS CURRENT REQUEST VERBATIM"), "invalid marker full history fallback")
    }
    let keys = [
        CompactionCountBudget.cacheKey(session: "s1", entry: "e1", model: "m1", marker: "stamp1"),
        CompactionCountBudget.cacheKey(session: "s2", entry: "e1", model: "m1", marker: "stamp1"),
        CompactionCountBudget.cacheKey(session: "s1", entry: "e2", model: "m1", marker: "stamp1"),
        CompactionCountBudget.cacheKey(session: "s1", entry: "e1", model: "m2", marker: "stamp1"),
        CompactionCountBudget.cacheKey(session: "s1", entry: "e1", model: "m1", marker: "stamp2")]
    expect(Set(keys).count == keys.count, "session model entry credential cache separated")
    cache = [:]
    _ = effective(dense, marker("results"), &cache, scope: keys[0])
    let other = effective(dense, marker("results"), &cache, scope: keys[1], counter: nil)
    expect(count(other) == denseWireCount, "other scope cannot replay count decision")
    let stable = CompactionCountBudget.fit(warmUp: old + tail, rest: [], summaryText: "S", pinnedRequest: nil, minimumDrop: old.count, count: { _ in 0 })
    expect(stable.dropped >= old.count, "minimum drop stable")
    var invocations = 0
    let blocked = CompactionCountBudget.fit(warmUp: dense, rest: rest, summaryText: "S", pinnedRequest: request, count: { _ in invocations += 1; return 100 })
    expect(blocked.after == 100 && invocations <= dense.count + 3, "bounded no progress")
    expect(CompactionCountBudget.failureReason(before: 100, after: 100, markerBefore: "a", markerAfter: "a") == "summary-unavailable", "unavailable summary bounded reason")
    expect(!AutoCompactTurnPolicy.madeProgress(before: 100, after: 100, markerBefore: "a", markerAfter: "b"), "no progress fails closed")
    var edited = dense
    edited[0].parts = [.text("EDITED SAME ANCHOR")]
    expect(CompactionCountBudget.snapshot(dense) != CompactionCountBudget.snapshot(edited), "full prefix detects text edit same anchor")
    edited = dense
    edited[1].parts = [.toolUse(id: "call_0|fc_0", name: "shell", input: ["command": "changed"])]
    expect(CompactionCountBudget.snapshot(dense) != CompactionCountBudget.snapshot(edited), "full prefix detects tool input edit")
    edited = dense
    edited[1].reasoningEcho = ReasoningEcho(providerKind: "openai-responses", modelId: "test-model", items: [.openaiReasoning(id: "r", encryptedContent: "e", summary: ["a"])])
    expect(CompactionCountBudget.snapshot(dense) != CompactionCountBudget.snapshot(edited), "full prefix detects real reasoning item")
}
run()
print("registered assertions executed=\(checks), failures=\(failures)")
if failures > 0 { exit(1) }
