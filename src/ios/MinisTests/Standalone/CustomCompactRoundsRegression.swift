// Standalone fixture appended after byte-for-byte production extraction.
// No XCTest, UIKit, model calls, database or UserDefaults.standard writes.
// HarnessRow is a storage-only environmental adapter; all business functions
// called here are the extracted production declarations in main.swift.
var assertionCount = 0
var failureCount = 0
var assertionNames: Set<String> = []
func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    assertionCount += 1
    let unique = assertionNames.insert(name).inserted
    if condition() && unique { print("PASS \(name)") }
    else { failureCount += 1; print("FAIL \(name)") }
}
typealias Policy = CustomCompactRoundPolicy
let suiteName = "CustomCompactRoundsRegression.\(UUID().uuidString)"
guard let isolatedDefaults = UserDefaults(suiteName: suiteName) else {
    fatalError("Cannot create isolated UserDefaults suite")
}
isolatedDefaults.removePersistentDomain(forName: suiteName)
expect(Policy.value(defaults: isolatedDefaults) == 0, "fresh install disabled")
for value in [0, 20, 30, 50, 1, 1000] {
    Policy.setValue(value, defaults: isolatedDefaults)
    expect(Policy.value(defaults: isolatedDefaults) == value, "settings accepted \(value)")
}
for value in [-1, 1001, Int.min, Int.max] {
    Policy.setValue(value, defaults: isolatedDefaults)
    expect(Policy.value(defaults: isolatedDefaults) == 0, "settings reject bounds \(value)")
}
for (name, value) in [("string", "20" as Any), ("bool true", true as Any),
                      ("bool false", false as Any), ("fraction", 20.5 as Any),
                      ("negative fraction", -0.5 as Any)] {
    isolatedDefaults.set(value, forKey: Policy.settingsKey)
    expect(Policy.value(defaults: isolatedDefaults) == 0, "settings reject \(name)")
}
Policy.setValue(20, defaults: isolatedDefaults)
let revisionA = isolatedDefaults.string(forKey: Policy.revisionKey)
Policy.setValue(30, defaults: isolatedDefaults)
let revisionB = isolatedDefaults.string(forKey: Policy.revisionKey)
Policy.setValue(20, defaults: isolatedDefaults)
let revisionA2 = isolatedDefaults.string(forKey: Policy.revisionKey)
expect(revisionA != nil && revisionA != revisionB && revisionA != revisionA2 && revisionB != revisionA2,
       "ABA settings revision re-arms")
Policy.setValue(20, defaults: isolatedDefaults)
expect(isolatedDefaults.string(forKey: Policy.revisionKey) == revisionA2, "same settings retain revision")
let modelA = "a/alpha", modelB = "b/alpha", modelC = "a/beta"
func effective(_ entry: String?) -> Int { Policy.effectiveLimit(for: entry, defaults: isolatedDefaults) }
func version(_ entry: String) -> String { Policy.attemptRevision(for: entry, defaults: isolatedDefaults) }
expect(effective(nil) == 20 && effective(modelA) == 20, "absent model inherits")
let versionA = version(modelA)
Policy.setOverride(7, for: modelA, defaults: isolatedDefaults)
expect(effective(modelA) == 7 && effective(modelB) == 20 && effective(modelC) == 20, "same name on other account isolated")
let version7 = version(modelA)
Policy.setOverride(0, for: modelB, defaults: isolatedDefaults)
Policy.setValue(50, defaults: isolatedDefaults)
expect(effective(modelA) == 7 && effective(modelB) == 0 && effective(modelC) == 50, "explicit off distinguished from inheritance")
expect(version(modelA) == version7 && versionA != version7, "unrelated revisions do not rearm override")
Policy.setOverride(1001, for: modelA, defaults: isolatedDefaults)
expect(effective(modelA) == 7, "invalid override does not overwrite")
Policy.setOverride(nil, for: modelB, defaults: isolatedDefaults)
expect(effective(modelB) == 50, "remove override restores global")
Policy.setOverride(1, for: modelA, defaults: isolatedDefaults)
Policy.setOverride(7, for: modelA, defaults: isolatedDefaults)
expect(version(modelA) != version7, "model ABA revision rearms")
Policy.setOverride(7, for: modelC, defaults: isolatedDefaults)
expect(version(modelC) != version(modelA), "equal thresholds use separate attempt scopes")
expect(Policy.parseLimit("1") == 1 && Policy.parseLimit("1000") == 1000, "model valid boundaries")
expect(["", "0", "-1", " 20", "10.5", "1e2", "1001", "２０"].allSatisfy { Policy.parseLimit($0) == nil }, "reject invalid model drafts")
isolatedDefaults.removePersistentDomain(forName: suiteName)

func key(_ session: String? = "S", _ marker: String? = "M", _ limit: Int = 20,
         _ revision: String? = "R") -> Policy.AttemptKey {
    .init(session: session, marker: marker, limit: limit, revision: revision)
}
var gate = Policy.AttemptGate()
expect(!gate.permits(key(), completedRounds: 19), "gate below N")
expect(gate.permits(key(), completedRounds: 20), "gate exact N threshold")
expect(gate.permits(key(), completedRounds: 21), "gate above N")
expect(!gate.permits(key("S", "M", 0), completedRounds: 1000), "gate disabled zero")
expect(!gate.permits(key("S", "M", 1001), completedRounds: 2000), "gate invalid limit")
gate.begin(key())
expect(!gate.permits(key(), completedRounds: 20), "failed same key across send stays spent")
expect(!gate.permits(key(), completedRounds: 100), "more rounds do not retry failure")
expect(gate.permits(key("S", "M2"), completedRounds: 20), "new marker allows retry")
expect(gate.permits(key("S2"), completedRounds: 20), "new session allows retry")
expect(gate.permits(key("S", "M", 1), completedRounds: 20), "limit change allows retry")
expect(gate.permits(key("S", "M", 20, "R2"), completedRounds: 20), "revision change allows retry")
gate.reset()
expect(gate.permits(key(), completedRounds: 20), "explicit reset allows retry")

let sequence: [Policy.Event] = [.prompt(id: "U1"), .other, .other, .completedReply,
                               .other, .completedReply, .prompt(id: "U2"), .other]
let first = Policy.completedRounds(in: sequence)
expect(first.count == 1 && first.first?.promptID == "U1", "unfinished prompt does not count")
expect(first.first?.replyIndex == 3, "first qualified reply anchor")
expect(Policy.completedRounds(in: [.completedReply, .other]).isEmpty, "orphan reply does not count")
expect(Policy.completedRounds(in: [.prompt(id: "U"), .other]).isEmpty, "tools only do not close prompt")
let duplicates = Policy.completedRounds(in: [.prompt(id: "D"), .completedReply,
                                            .prompt(id: "D"), .completedReply])
expect(duplicates.count == 1, "duplicate prompt ID counted once")
let many = Policy.completedRounds(in: (0..<50).flatMap { [Policy.Event.prompt(id: "P\($0)"), .completedReply] })
for limit in [1, 20, 30, 50] {
    expect(Policy.count(Array(many.prefix(limit)), afterCoveredIndex: -1) == limit,
           "N completed threshold \(limit)")
}
expect(Policy.count(first, afterCoveredIndex: 3) == 0, "covered reply warmup not double counted")
expect(Policy.count(first, afterCoveredIndex: 2) == 1, "straddling round charged by reply index")
expect(!Policy.madeProgress(before: 2, after: 2, markerBefore: "M", markerAfter: "M2", boundaryResolved: true),
       "marker change without count decrease is no progress")
expect(!Policy.madeProgress(before: 2, after: 1, markerBefore: "M", markerAfter: "M", boundaryResolved: true),
       "count decrease without marker change is no progress")
expect(!Policy.madeProgress(before: 2, after: 1, markerBefore: "M", markerAfter: "M2", boundaryResolved: false),
       "unresolved boundary is no progress")
expect(!Policy.madeProgress(before: 2, after: 1, markerBefore: "M", markerAfter: nil, boundaryResolved: true),
       "missing marker is no progress")
expect(Policy.madeProgress(before: 2, after: 1, markerBefore: "M", markerAfter: "M2", boundaryResolved: true),
       "marker change and count decrease make progress")

func user(_ text: String, id: String) -> AgentMessage {
    var message = AgentMessage(role: .user, parts: [.text(text)])
    message.dbMessageId = id
    return message
}
func reply(_ text: String, id: String, success: Bool?, interrupted: Bool = false) -> AgentMessage {
    var message = AgentMessage(role: .assistant, parts: [.text(text)])
    message.dbMessageId = id
    message.isSuccessfulTurnEnd = success
    message.isInterrupted = interrupted
    return message
}
func uiUser(_ message: AgentMessage) -> HarnessRow {
    HarnessRow(role: .user, historyAnchorId: message.anchorId)
}
func uiReply(_ message: AgentMessage, error: String? = nil) -> HarnessRow {
    HarnessRow(role: .assistant, historyAnchorId: message.anchorId,
               error: error, completedAt: Date(), isSuccessfulTurnEnd: message.isSuccessfulTurnEnd)
}
let u1 = user("real question", id: "U1")
let u2 = user("next unanswered question", id: "U2")
let a1 = reply("partial output", id: "A1", success: false)
let a2 = reply("complete answer", id: "A2", success: true)
let activeID = UUID()
func scan(_ answer: AgentMessage) -> [Policy.Round] {
    let vm = AIChatViewModel(agentHistory: [u1, answer, u2],
                            messages: [uiUser(u1), uiReply(answer), uiUser(u2)])
    return vm.completedCustomCompactRounds()
}
expect(scan(reply("old text", id: "old", success: nil)).isEmpty, "legacy nil success fact does not count")
expect(scan(a1).isEmpty, "failed text with cleared error does not count")
expect(scan(reply("truncated text", id: "max_tokens", success: false)).isEmpty,
       "truncation with cleared error does not count")
expect(scan(reply("interrupted text", id: "interrupt", success: true, interrupted: true)).isEmpty,
       "interrupted reply does not count")
expect(scan(reply(" \n", id: "empty", success: true)).isEmpty, "whitespace successful reply does not count")
expect(scan(reply(RawMessage.internalBridgeText, id: "bridge", success: true)).isEmpty,
       "bridge successful reply does not count")
var toolReply = a2
toolReply.parts.append(.toolUse(id: "tool", name: "test", input: [:]))
expect(scan(toolReply).isEmpty, "tool use text does not close user round")
expect(scan(a2).count == 1, "explicit successful visible text closes user round")

var resumed = AIChatViewModel(agentHistory: [u1, a1, a2, u2],
    messages: [uiUser(u1), uiReply(a1), uiReply(a2), uiUser(u2)])
let resumedRounds = resumed.completedCustomCompactRounds()
expect(resumedRounds.count == 1 && resumedRounds.first?.replyIndex == 2,
       "Resume A1 false A2 true selects A2")
let resumedAnchor = resumed.customCompactAnchor(rounds: resumedRounds, afterCoveredIndex: -1,
                                               excludingAssistantID: activeID)
expect(resumedAnchor?.dbID == "A2" && resumedAnchor?.uiID == resumed.messages[2].id,
       "Resume exact UI and DB anchor protects U2")
var noDB = resumed
noDB.agentHistory[2].dbMessageId = nil
expect(noDB.customCompactAnchor(rounds: resumedRounds, afterCoveredIndex: -1,
                               excludingAssistantID: activeID) == nil, "missing DB anchor fails closed")

// Tool results, callbacks, summaries and internal nudges are original-history
// inputs, not fabricated events; exercise the real classifier and adapter.
for (name, text) in [("callback", "<agent_callback job=\"x\">done</agent_callback>"),
                     ("summary", "<context-summary>old conversation</context-summary>"),
                     ("reminder", "<system-reminder>internal</system-reminder>"),
                     ("nudge", RawMessage.scheduledResumeNudgeText),
                     ("browser takeover", "[Browser takeover] control changed")] {
    let internalUser = user(text, id: name)
    expect(!AIChatViewModel.isCustomCompactUserPrompt(internalUser), "synthetic prompt excluded \(name)")
    let vm = AIChatViewModel(agentHistory: [u1, a2, internalUser, a2, u2],
                            messages: [uiUser(u1), uiReply(a2), uiUser(u2)])
    expect(vm.completedCustomCompactRounds().count == 1,
           "internal followup does not add round \(name)")
}
var toolResult = user("tool explanatory text", id: "tool-result")
toolResult.parts.append(.toolResult(id: "tool", name: "test", content: "done", isError: false))
expect(!AIChatViewModel.isCustomCompactUserPrompt(toolResult), "tool result with text is not prompt")
let imageOnly = AgentMessage(role: .user, parts: [.imageData(data: Data([1]), mimeType: "image/png")])
expect(AIChatViewModel.isCustomCompactUserPrompt(imageOnly), "real image-only prompt counts")
expect(!AIChatViewModel.isCustomCompactUserPrompt(user(" \n", id: "blank")), "empty user does not count")

// A queue boundary refresh itself is guarded in the literal loop source. Here
// execute the same production scanner/gate on the pre/post-boundary histories;
// this does not pretend to run the asynchronous queue dispatcher.
let beforeQueue = AIChatViewModel(agentHistory: [u1], messages: [uiUser(u1)])
expect(beforeQueue.completedCustomCompactRounds().isEmpty,
       "queue U1 before normal completion has zero rounds")
let afterQueue = AIChatViewModel(agentHistory: [u1, a2, u2],
                                messages: [uiUser(u1), uiReply(a2), uiUser(u2)])
let refreshedRounds = afterQueue.completedCustomCompactRounds()
expect(Policy.AttemptGate().permits(key("S", nil, 1),
       completedRounds: Policy.count(refreshedRounds, afterCoveredIndex: -1)),
       "queue U1 completed then U2 triggers N1")
expect(refreshedRounds.count == 1 && refreshedRounds.first?.promptID == u1.anchorId.uuidString,
       "queued U2 remains unanswered and uncharged")

func marker(version: Int, firstKept: String? = nil, last: String? = nil,
            summary: String = "summary") -> CompactMarker {
    CompactMarker(id: "M", sessionId: "S", summary: summary, firstKeptSortOrder: 0,
        compactedCount: 1, createdAt: Date(), uiBoundarySortOrder: nil,
        boundaryMessageId: nil, firstKeptMessageId: firstKept,
        lastCompactedMessageId: last, version: version)
}
var boundaries = afterQueue
expect(boundaries.customCompactCoveredIndex().index == -1 && boundaries.customCompactCoveredIndex().resolved,
       "no marker charges original history")
boundaries.cachedLatestMarker = marker(version: 2, last: "A2")
expect(boundaries.customCompactCoveredIndex().index == 1 && boundaries.customCompactCoveredIndex().resolved,
       "v2 inclusive DB boundary")
expect(Policy.count(refreshedRounds, afterCoveredIndex: boundaries.customCompactCoveredIndex().index) == 0,
       "v2 kept warmup reply not recounted")
boundaries.cachedLatestMarker = marker(version: 1, firstKept: "U2")
expect(boundaries.customCompactCoveredIndex().index == 1 && boundaries.customCompactCoveredIndex().resolved,
       "v1 first kept minus one")
boundaries.cachedLatestMarker = marker(version: 2, last: "deleted")
expect(boundaries.customCompactCoveredIndex().index == -1 && !boundaries.customCompactCoveredIndex().resolved,
       "unresolved v2 conservatively counts full history")
boundaries.cachedLatestMarker = marker(version: 2, last: "A2", summary: " \n")
expect(!boundaries.customCompactCoveredIndex().resolved, "blank marker summary unresolved")

for text in ["1", "20", "30", "50", "1000", "0001"] {
    expect(CustomInputProbe(customText: text).result == Int(text), "ASCII valid \(text)")
}
for (name, text) in [("empty", ""), ("zero", "0"), ("above max", "1001"),
                     ("negative", "-1"), ("plus", "+20"), ("fraction", "20.0"),
                     ("exponent", "2e1"), ("leading whitespace", " 20"),
                     ("trailing whitespace", "20 "), ("newline", "20\n"),
                     ("fullwidth", "２０"), ("Arabic digits", "٢٠"),
                     ("overflow", String(repeating: "9", count: 100))] {
    expect(CustomInputProbe(customText: text).result == nil, "ASCII invalid \(name)")
}
// The terminal-completion fact is independently tested across every veto.
expect(Policy.isSuccessfulTurnEnd(isEndTurn: true, isStreamInterrupted: false,
    hasError: false, userDidCancel: false, taskIsCancelled: false,
    hasToolCalls: false, hasVisibleNonBridgeText: true), "normal endTurn creates positive fact")
for veto in 0..<7 {
    expect(!Policy.isSuccessfulTurnEnd(isEndTurn: veto != 0, isStreamInterrupted: veto == 1,
        hasError: veto == 2, userDidCancel: veto == 3, taskIsCancelled: veto == 4,
        hasToolCalls: veto == 5, hasVisibleNonBridgeText: veto != 6),
        "terminal fact veto \(veto)")
}
let callback = user("<agent_callback job=\"x\">done</agent_callback>", id: "callback-only")
let callbackOnly = AIChatViewModel(agentHistory: [u1, a1, callback, a2],
    messages: [uiUser(u1), uiReply(a1), uiReply(a2)])
expect(callbackOnly.completedCustomCompactRounds().isEmpty,
       "callback answer cannot complete failed real prompt")
expect(!callbackOnly.customCompactHasRealDispatchPrompt(), "callback dispatch does not re-arm cadence")
expect(afterQueue.customCompactHasRealDispatchPrompt(), "queued real user dispatch re-arms cadence")
let later = reply("later internal followup", id: "A3", success: true)
let followup = AIChatViewModel(agentHistory: [u1, a2, later, u2],
    messages: [uiUser(u1), uiReply(a2), uiReply(later), uiUser(u2)])
let followupRounds = followup.completedCustomCompactRounds()
expect(followupRounds.first?.replyIndex == 1, "real adapter anchors first qualified successful reply")
let followupAnchor = followup.customCompactAnchor(rounds: followupRounds,
    afterCoveredIndex: -1, excludingAssistantID: activeID)
expect(followupAnchor?.dbID == "A2",
       "first qualified reply exact DB anchor retained")
print("registered assertions executed=\(assertionCount), failures=\(failureCount)")
if failureCount > 0 { exit(1) }
