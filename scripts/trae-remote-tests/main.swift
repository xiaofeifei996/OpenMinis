import Foundation

private struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw TestFailure(message: message) }
}

private func value<T>(_ item: T?, _ label: String) throws -> T {
    guard let item else { throw TestFailure(message: "missing \(label)") }
    return item
}

private func jsonObject(_ text: String) throws -> [String: Any] {
    guard let data = text.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw TestFailure(message: "expected JSON object: \(text)")
    }
    return object
}

/// Feed a complete SSE frame through the parser the way the transport does.
private func feed(_ parser: inout TraeRemoteWire.Parser, _ frame: String) -> [TraeRemoteWire.Event] {
    var out: [TraeRemoteWire.Event] = []
    for line in frame.split(separator: "\n", omittingEmptySubsequences: false) {
        out += parser.consume(String(line))
    }
    return out
}

private var failures = 0

private func test(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        print("PASS \(name)")
    } catch {
        failures += 1
        print("FAIL \(name): \(error)")
    }
}

test("Remote Auto is disabled to prevent account-side task sync") {
    try check(!TraeRemoteWire.sessionsEnabled, "Remote sessions must stay disabled")
    let chinese = TraeRemoteWire.unavailableMessage(isInternational: false)
    let english = TraeRemoteWire.unavailableMessage(isInternational: true)
    try check(chinese.contains("停用 Trae Auto") && chinese.contains("具体模型"),
              "China account explains the local block and manual selection")
    try check(english.contains("disabled") && english.contains("specific model"),
              "international account explains the local block and manual selection")
}

test("chat and Quick Test session URL contains the API prefix exactly once") {
    for origin in ["https://trae-api-cn.mchost.guru", "https://coresg-normal.trae.ai",
                   "https://trae-api-cn.mchost.guru/", "https://example.com/proxy"] {
        let url = try value(TraeRemoteWire.sessionURL(origin: origin), "session URL")
        let root = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
        try check(url.absoluteString == root + "/api/remote/v1/chat_sessions", "exact create URL")
        try check(url.path.components(separatedBy: "/api/remote/v1").count == 2,
                  "API prefix appears exactly once")
    }
}

test("events URL keeps the API prefix once even with a trailing-slash origin") {
    for origin in ["https://trae-api-cn.mchost.guru", "https://trae-api-cn.mchost.guru/"] {
        let url = try value(
            TraeRemoteWire.eventsURL(origin: origin, sessionId: "s1", messageId: "m1"),
            "events URL")
        try check(url.absoluteString
            == "https://trae-api-cn.mchost.guru/api/remote/v1/chat_sessions/s1/events"
                + "?reply_to_message_id=m1", "exact events URL: \(url.absoluteString)")
        try check(!url.absoluteString.contains("//api"), "no doubled slash before the API prefix")
    }
}

test("create and events failures are distinguishable and name the HTTP status") {
    for origin in ["https://trae-api-cn.mchost.guru"] {
        let create = TraeRemoteWire.describeHTTPFailure(status: 409, stage: .createSession)
        let events = TraeRemoteWire.describeHTTPFailure(status: 409, stage: .readEvents)
        try check(create.contains("409"), "create message shows the status")
        try check(create.contains("while creating the session"), "create stage named")
        try check(events.contains("while reading the reply stream"), "events stage named")
        try check(create != events, "the two stages must not share one sentence")
        let other = TraeRemoteWire.describeHTTPFailure(status: 401, stage: .createSession)
        try check(other.contains("authentication"), "401 keeps its specific reason")
        try check(!create.contains(origin), "no upstream detail is echoed")
    }
}

test("a failed create may add only a bounded business code") {
    func body(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
    let plain = TraeRemoteWire.describeCreateFailure(status: 409, body: try body([:]))
    try check(plain.contains("HTTP 409"), "status kept")
    try check(plain.contains("while creating the session"), "stage kept")
    try check(!plain.contains("business code"), "no code invented")

    let coded = TraeRemoteWire.describeCreateFailure(
        status: 409, body: try body(["code": 991502]))
    try check(coded.contains("business code 991502"), "bounded code surfaced")
    try check(coded.contains("while creating the session"), "stage kept with a code")

    let nested = TraeRemoteWire.describeCreateFailure(
        status: 409, body: try body(["error": ["code": 40001]]))
    try check(nested.contains("business code 40001"), "nested error code surfaced")

    let privateText = "Authorization: Cloud-IDE-JWT secret-value"
    let noisy = TraeRemoteWire.describeCreateFailure(
        status: 409, body: try body(["message": privateText, "detail": privateText,
                                     "code": 12345678901]))
    try check(!noisy.contains("secret-value"), "upstream text is never echoed")
    try check(!noisy.contains("12345678901"), "an out-of-range code is dropped")

    let notJSON = TraeRemoteWire.describeCreateFailure(
        status: 409, body: Data("<html>conflict</html>".utf8))
    try check(notJSON == plain, "non-JSON bodies fall back to the fixed sentence")
}

test("an in-progress conflict is reported, never retried") {
    func body(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
    let transient = try body(["code": 991210])
    try check(TraeRemoteWire.isTransientCreateConflict(status: 409, body: transient),
              "409 + 991210 is recognised")
    try check(TraeRemoteWire.isTransientCreateConflict(
                status: 409, body: try body(["error": ["code": 991210]])),
              "a nested code counts too")
    try check(!TraeRemoteWire.isTransientCreateConflict(status: 409, body: try body([:])),
              "an unidentified 409 is not this conflict")
    try check(!TraeRemoteWire.isTransientCreateConflict(
                status: 409, body: try body(["code": 991502])),
              "the parallel-limit code is a different failure")
    try check(!TraeRemoteWire.isTransientCreateConflict(status: 400, body: transient),
              "only a 409 carries it")

    let message = TraeRemoteWire.describeCreateFailure(status: 409, body: transient)
    try check(message.contains("still working on an earlier session"), "the cause is explained")
    try check(message.contains("991210"), "the code is shown")
    try check(message.contains("while creating the session"), "stage kept")
}

test("a finished turn deletes its account-side session") {
    let base = "https://trae-api-cn.mchost.guru/api/remote/v1/chat_sessions"
    try check(TraeRemoteWire.deleteURL(origin: "https://trae-api-cn.mchost.guru",
                                       sessionId: "abc")?.absoluteString == base + "/abc",
              "delete targets the session, not the collection")
    try check(TraeRemoteWire.deleteURL(origin: "https://trae-api-cn.mchost.guru/",
                                       sessionId: "abc")?.absoluteString == base + "/abc",
              "a trailing-slash origin keeps one separator")
    try check(TraeRemoteWire.deleteURL(origin: "https://trae-api-cn.mchost.guru",
                                       sessionId: "") == nil,
              "an empty id must never delete the whole collection")
}

test("the create body matches the vendor's Remote shape") {
    let turn = TraeRemoteWire.turn(model: "auto", query: "hi")
    let body = TraeRemoteWire.createBody(turn: turn)
    guard let initial = body["initial_message"] as? [String: Any] else {
        throw TestFailure(message: "initial_message missing")
    }
    // A Remote session takes SoloAgent; solo_agent_remote is the directory id
    // and makes the service create a session it then fails.
    try check(initial["agent_type"] as? String == "solo_agent", "remote agent type")
    try check(initial["agent_id"] == nil, "the vendor omits agent_id for Remote")
    try check(initial["chat_session_id"] == nil, "no empty session id is sent")
    try check(body["auto_create_project"] == nil, "no project auto-create flag")
    // query is JSON.stringify(text), not the bare transcript.
    try check(initial["query"] as? String == "\"hi\"", "query is a JSON string")
    let tricky = TraeRemoteWire.encodeJSONString("a\"b\nc")
    // A bare JSON string is a fragment, so wrap it back into an array to read
    // it with the same parser the transport uses.
    let decoded = try JSONSerialization.jsonObject(
        with: Data(("[" + tricky + "]").utf8)) as? [String]
    try check(decoded?.first == "a\"b\nc", "quotes and newlines survive the round trip")
}

test("no transport maps a failed request without naming its stage") {
    let sources = [TraeRemoteWire.describeHTTPFailure(status: 500, stage: .createSession),
                   TraeRemoteWire.describeHTTPFailure(status: 503, stage: .readEvents)]
    for text in sources {
        try check(text.contains(" Failed ") && text.hasSuffix("."), "stage suffix present")
    }
}

test("auto names no model and asks the service to choose") {
    let turn = TraeRemoteWire.turn(model: "auto", query: "hi")
    try check(turn.strategy == "auto", "auto strategy")
    try check(turn.modelName.isEmpty, "auto must not name a model")
    try check(turn.agentType == "solo_agent", "agent type")
    try check(TraeRemoteWire.turn(model: "", query: "x").strategy == "auto", "empty id is auto")
}

test("create body omits any effort field") {
    let body = TraeRemoteWire.createBody(turn: TraeRemoteWire.turn(model: "auto", query: "q"))
    let encoded = TraeRemoteWire.encode(body, fallback: "")
    try check(!encoded.contains("reasoning_effort"), "no reasoning_effort on the session wire")
    try check(!encoded.contains("thinking"), "no thinking field on the session wire")
    let initial = try value(body["initial_message"] as? [String: Any], "initial_message")
    try check(initial["model_selection_strategy"] as? String == "auto", "strategy on wire")
    try check((initial["model_name"] as? String) == "", "empty model name")
    try check(body["origin"] as? String == "web", "web origin")
}

test("named model is manual, never the auto strategy") {
    let turn = TraeRemoteWire.turn(model: "glm-5.4", query: "x")
    try check(turn.strategy == "manual", "manual strategy")
    try check(turn.modelName == "glm-5.4", "model name passed through")
}

test("headers use the web client fingerprint") {
    let headers = TraeRemoteWire.headers(token: "t", origin: "https://solo.trae.cn")
    try check(headers["X-Trae-Client-Type"] == "web", "web client type")
    try check(headers["Authorization"] == "Cloud-IDE-JWT t", "token header")
    try check(headers["Origin"] == "https://solo.trae.cn", "origin")
    try check(headers["Referer"] == "https://solo.trae.cn/", "referer")
    try check(headers["Accept"] == "application/json", "json accept for create")
    try check(TraeRemoteWire.streamHeaders(headers)["Accept"] == "text/event-stream", "sse accept")
}

test("query is one flattened string with role labels") {
    let query = TraeRemoteWire.flattenQuery([
        (role: "system", text: "be brief"),
        (role: "user", text: "hi"),
        (role: "assistant", text: "hello"),
        (role: "tool", text: "ok"),
    ])
    let parts = try JSONSerialization.jsonObject(
        with: Data(query.utf8)) as? [[String: Any]]
    let content = (parts?.first?["data"] as? [String: Any])?["content"] as? String ?? ""
    try check(content.contains("[System]\nbe brief"), "system label")
    try check(content.contains("hi"), "user text")
    try check(content.contains("[Assistant]\nhello"), "assistant label")
    try check(content.contains("[Client Tool Result]\nok"), "tool label")
}

test("cumulative thoughts emit only the new suffix") {
    var parser = TraeRemoteWire.Parser()
    let first = feed(&parser, "event: plan_item\ndata: {\"plan_item\":{\"thought\":\"Hel\"}}\n")
    let second = feed(&parser, "event: plan_item\ndata: {\"plan_item\":{\"thought\":\"Hello\"}}\n")
    let repeated = feed(&parser, "event: plan_item\ndata: {\"plan_item\":{\"thought\":\"Hello\"}}\n")
    try check(first == [.text("Hel")], "first snapshot: \(first)")
    try check(second == [.text("lo")], "suffix only: \(second)")
    try check(repeated.isEmpty, "a repeated snapshot adds nothing: \(repeated)")
}

test("the finish tool carries the visible answer") {
    var parser = TraeRemoteWire.Parser()
    let events = feed(&parser,
        "event: plan_item\ndata: {\"plan_item\":{\"tool_call_info\":{\"name\":\"finish\",\"params\":{\"summary\":\"AUTO_OK\"}}}}\n")
    try check(events == [.text("AUTO_OK")], "finish summary: \(events)")
}

test("remote sandbox tools never become local tool calls") {
    var parser = TraeRemoteWire.Parser()
    let events = feed(&parser,
        "event: plan_item\ndata: {\"plan_item\":{\"thought\":\"\",\"tool_call_info\":{\"name\":\"SomeSandboxTool\",\"params\":{\"command\":\"ls\"},\"result\":{\"status\":\"success\"}}}}\n")
    try check(events.isEmpty, "sandbox tool produced no local event: \(events)")
}

test("error frames fail safely without echoing the body") {
    var parser = TraeRemoteWire.Parser()
    let events = feed(&parser,
        "event: error\ndata: {\"code\":3003,\"message\":\"secret prompt text\"}\n")
    guard case .failed(let message)? = events.first else {
        throw TestFailure(message: "expected a failure event: \(events)")
    }
    try check(!message.contains("secret prompt text"), "upstream text withheld")
    try check(message.contains("code 3003"), "bounded numeric code kept: \(message)")
}

test("tool blocks are parsed and removed from visible text") {
    var seen = Set<String>()
    let events = TraeRemoteWire.Parser.splitToolBlocks(
        "Checking.<opencode_tool_call>{\"name\":\"web_search\",\"input\":{\"q\":\"x\"}}</opencode_tool_call>",
        seen: &seen)
    try check(events.first == .text("Checking."), "visible text kept: \(events)")
    guard case .toolCall(let name, let arguments)? = events.last else {
        throw TestFailure(message: "expected a tool call: \(events)")
    }
    try check(name == "web_search", "tool name")
    let parsed = try jsonObject(arguments)
    try check(parsed["q"] as? String == "x", "tool arguments")
}

test("divergent snapshot does not duplicate text") {
    try check(TraeRemoteWire.Parser.delta("abcd", after: "abXY") == "cd", "shared prefix dropped")
    try check(TraeRemoteWire.Parser.delta("ab", after: "abcd") == "", "shorter snapshot is stale")
}

test("usage and done arrive as events") {
    var parser = TraeRemoteWire.Parser()
    let usage = feed(&parser, "event: token_usage\ndata: {\"prompt_tokens\":5,\"completion_tokens\":7}\n")
    try check(usage == [.usage(input: 5, output: 7)], "usage: \(usage)")
    let done = feed(&parser, "event: done\ndata: {\"finish_reason\":\"stop\"}\n")
    try check(done == [.done(reason: "stop")], "done: \(done)")
    try check(parser.finish().isEmpty, "no duplicate terminal event")
}

if failures > 0 {
    print("\(failures) failure(s)")
    exit(1)
}
print("All Trae remote wire checks passed")
