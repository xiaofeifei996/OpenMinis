#!/usr/bin/env python3
"""Offline simple OpenAI streaming regression; no requests or credentials.

Python tests below are SOURCE/STATIC checks, NOT Swift runtime tests. When
swiftc is present, compile the actual production stream pump, parsers, error
mapper, chunk/usage types and LLMError in a fake normalized-SSE harness. Only
transport (including its cancellable task), the nil-native balance sink, Trae
translation and unused Raccoon dependencies are stubbed. The fake input stays
open unless a case explicitly closes it; DONE and Responses terminal cases
must finish the business sequence without EOF. A hung pump fails via the
executable timeout. This is not a URLSession/iOS/live-provider test.

CI (macOS or Linux with Swift):
    python3 scripts/test_openai_simple_completion.py --require-swift
Without swiftc, the default run explicitly SKIPS runtime; --require-swift FAILS.
"""
import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PROVIDERS = ROOT / "src/ios/Providers"
SOURCE = (PROVIDERS / "OpenAI/OpenAIProvider.swift").read_text()
TYPES = (PROVIDERS / "LLMTypes.swift").read_text()
REQUIRE_SWIFT = False


def between(text, start, end):
    if text.count(start) != 1:
        raise AssertionError(f"Expected one source anchor: {start!r}")
    begin = text.index(start) + len(start)
    return text[begin:text.index(end, begin)]


def method(signature):
    """Production methods end at the next four-space closing brace."""
    if SOURCE.count(signature) != 1:
        raise AssertionError(f"Expected one method: {signature}")
    start = SOURCE.index(signature)
    end = SOURCE.index("\n    }", start) + len("\n    }")
    return SOURCE[start:end]


SIMPLE = method("    private func streamMessage(\n")
PUMP = SIMPLE[SIMPLE.index("        let streamTrace = trace.streamTrace"):SIMPLE.rindex("\n    }")]
LINES = method("    private static func responseLines(").replace('URLSession.AsyncBytes', 'FakeByteStream')
HELPERS = "\n".join(method(signature) for signature in (
    "    func parseResponsesAPITextDelta(",
    "    func parseResponsesAPIUsage(",
    "    private func parseChatCompletionsUsage(",
    "    private func parseResponsesAPIUsageDict(",
    "    func mapError(",
))
CHUNKS = "enum LLMStreamChunk:" + between(
    TYPES, "enum LLMStreamChunk:", "\n// MARK: - Model ID")

# The unmodified production pump below sees fake normalized SSE lines, not a
# Python reimplementation of terminal semantics. All expectations are in Swift.
HARNESS = r'''
import Foundation
import CoreFoundation

func AppLocalized(_ key: String, comment: String) -> String { key }
struct FakeTrace: Sendable {
    var streamTrace: FakeTrace? { nil }
    func markFirstLine() {}
    func bytes(_ line: String) {}
}
enum NetCancelLog {
    case streamCancelled
    static func note(_ event: Self, site: String) {}
}
struct LLMCancelGate {
    static let shared = Self()
    func enqueue(_ label: String, afterHandshakeOf task: FakeTransportTask, _ end: () -> Void) {
        precondition(label == "openai.stream.end")
        end() // In-memory transport has no outstanding handshake.
    }
}
struct TraeStreamState {
    mutating func consume(_ normalized: String) throws -> [String] { [normalized] }
    mutating func finish() throws -> [String] { [] }
}

// Offline transport double: normalized lines plus the task.cancel() surface
// used by production. Cancellation is immediately acknowledged by this fake;
// transport-finish ordering is covered by test_native_balance_transport_finish.py.
final class FakeTransportTask: @unchecked Sendable {
    let input: AsyncThrowingStream<String, Error>.Continuation
    init(_ input: AsyncThrowingStream<String, Error>.Continuation) { self.input = input }
    func cancel() { input.finish(throwing: CancellationError()) }
}
struct FakeByteStream: Sendable {
    let lines: AsyncThrowingStream<String, Error>
    let task: FakeTransportTask
}

// No coordinator, account, stamp or credential behavior is simulated here.
// The responseLines sink below rejects non-nil native consumption explicitly.
struct NativeBalanceConsumption: Sendable {}

final class FakeSession: @unchecked Sendable {
    let input: AsyncThrowingStream<String, Error>.Continuation
    let task: FakeTransportTask
    private let lock = NSLock()
    private var invalidated = false
    init(_ input: AsyncThrowingStream<String, Error>.Continuation) {
        self.input = input; task = FakeTransportTask(input)
    }
    func finishTasksAndInvalidate() {
        lock.lock(); invalidated = true; lock.unlock()
        input.finish(throwing: CancellationError())
    }
    var didInvalidate: Bool {
        lock.lock(); defer { lock.unlock() }; return invalidated
    }
}

// These branches are irrelevant to the isolated simple OpenAI path. Fail
// loudly if a fixture accidentally starts depending on the Raccoon stub.
final class RaccoonAccountGate {
    static let shared = RaccoonAccountGate()
    static let suspiciousFloor: TimeInterval = 0
    static let restrictedFloor: TimeInterval = 0
    func block(instanceId: String, code: Int, retryAfter: TimeInterval?) {
        fatalError("Unexpected Raccoon dependency")
    }
    func remaining(instanceId: String) -> TimeInterval? {
        fatalError("Unexpected Raccoon dependency")
    }
}

final class Probe: @unchecked Sendable {
    let usesChatCompletionsAPI: Bool
    let streamTranslator: Bool?
    let isRaccoonProvider = false
    let raccoonInstanceId: String? = nil
    init(chat: Bool = false, trae: Bool = false) {
        usesChatCompletionsAPI = chat; streamTranslator = trae ? true : nil
    }
    static func raccoonRestrictionCode(from body: String) -> Int? { nil }
    static func finishNativeBalanceRequest(_ nativeConsumption: NativeBalanceConsumption?) async {
        guard case nil = nativeConsumption else {
            fatalError("Offline simple-completion fixture requires nil native consumption")
        }
    }
__LINES__
    func stream(_ byteStream: FakeByteStream, session: FakeSession)
        -> AsyncThrowingStream<LLMStreamChunk, Error> {
        let trace = FakeTrace()
        let consumption: NativeBalanceConsumption? = nil
__PUMP__
    }
__HELPERS__
}

struct Snapshot {
    var chunks: [LLMStreamChunk] = []
    var error: Error?
    var labels: [String] {
        chunks.map {
            switch $0 {
            case .started: return "started"
            case .text(let text): return "text:" + text
            case .usage: return "usage"
            case .finished(let reason): return "finished:" + (reason ?? "nil")
            }
        }
    }
}

struct Failure: Error { let message: String }
func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure(message: message) }
}
func announce(_ name: String) {
    FileHandle.standardError.write(Data(("SWIFT CASE: " + name + "\n").utf8))
}
func frame(_ event: [String: Any]) -> String {
    "data: " + String(data: try! JSONSerialization.data(withJSONObject: event), encoding: .utf8)!
}
func delta(_ text: String) -> String { frame(["type": "response.output_text.delta", "delta": text]) }
func completed(_ response: [String: Any] = [:]) -> String {
    frame(["type": "response.completed", "response": response])
}

func run(_ frames: [String], chat: Bool = false, trae: Bool = false,
         eof: Bool = false,
         closeError: Error? = nil) async -> (Snapshot, FakeSession) {
    var feed: AsyncThrowingStream<String, Error>.Continuation!
    let input = AsyncThrowingStream<String, Error> { feed = $0 }
    let session = FakeSession(feed)
    let output = Probe(chat: chat, trae: trae).stream(
        FakeByteStream(lines: input, task: session.task), session: session)
    for frame in frames { feed.yield(frame) }
    if let error = closeError { feed.finish(throwing: error) }
    else if eof { feed.finish() }
    // No EOF/[DONE] is manufactured for the default (keep-open) cases.
    var snapshot = Snapshot()
    do {
        for try await chunk in output {
            snapshot.chunks.append(chunk)
        }
    }
    catch { snapshot.error = error }
    return (snapshot, session)
}

@discardableResult
func success(_ name: String, _ frames: [String], _ labels: [String],
             chat: Bool = false, trae: Bool = false, eof: Bool = false) async throws -> Snapshot {
    announce(name)
    let (result, session) = await run(frames, chat: chat, trae: trae, eof: eof)
    try check(result.error == nil, "\(name): unexpected error \(String(describing: result.error))")
    try check(result.labels == labels, "\(name): \(result.labels) != \(labels)")
    try check(session.didInvalidate, "\(name): session cleanup missing")
    return result
}

func failure(_ name: String, _ frames: [String], _ message: String,
             transient: Bool = false) async throws {
    announce(name)
    let (result, session) = await run([delta("partial")] + frames)
    try check(result.labels == ["started", "text:partial"], "\(name): partial reported successful")
    try check(session.didInvalidate, "\(name): error cleanup missing")
    guard let error = result.error as? LLMError else {
        throw Failure(message: "\(name): missing typed error \(String(describing: result.error))")
    }
    switch error {
    case .transientError(let detail, _):
        try check(transient && detail.contains(message), "\(name): wrong transient error: \(detail)")
    case .providerError(let detail):
        try check(!transient && detail.contains(message), "\(name): wrong provider error: \(detail)")
    default: throw Failure(message: "\(name): missing/wrong typed error \(String(describing: result.error))")
    }
}
'''

MAIN = r'''
@main struct Regression {
    static func main() async throws {
        let terminal = completed([
            "status": "completed",
            "usage": ["input_tokens": 12, "output_tokens": 5,
                      "input_tokens_details": ["cached_tokens": 4]],
            "output": [["content": [["text": "must not append full snapshot"]]]]
        ])
        let result = try await success("completed without EOF; usage once, before finish", [
            ": keep-alive", "event: response.output_text.delta", "", "data: malformed",
            delta("rewrite").replacingOccurrences(of: "data: ", with: "data:"),
            terminal, terminal, delta("must not read after terminal")
        ], ["started", "text:rewrite", "usage", "finished:completed"])
        let usages = result.chunks.compactMap { chunk -> LLMUsage? in
            if case .usage(let usage) = chunk { return usage }; return nil
        }
        try check(usages.count == 1, "completed usage must be emitted once")
        let usage = usages[0]
        try check(usage.inputTokens == 8 && usage.outputTokens == 5
                  && usage.cacheReadInputTokens == 4 && usage.cacheCreationInputTokens == nil,
                  "production completed usage/cache parsing changed")
        try await success("completed without usage or response details", [
            frame(["type": "response.completed"])
        ], ["started", "finished:completed"])
        try await success("output_text.done is not response completion", [
            delta("a"), frame(["type": "response.output_text.done", "text": "a"]),
            delta("b"), completed()
        ], ["started", "text:a", "text:b", "finished:completed"])
        try await success("Responses legacy DONE remains accepted", [delta("a"), "data:[DONE]"],
                          ["started", "text:a", "finished:nil"])

        for (code, transient) in [("server_error", true), ("rate_limit_exceeded", true),
                                  ("invalid_prompt", false)] {
            try await failure("failed: " + code, [frame([
                "type": "response.failed", "response": [
                    "status": "failed", "error": ["code": code, "message": "synthetic failure"]]
            ])], "[\(code)] synthetic failure", transient: transient)
        }
        try await failure("failed without details", [frame(["type": "response.failed"])],
                          "[unknown] response.failed with no error detail")
        for reason in ["max_output_tokens", "content_filter"] {
            try await failure("incomplete: " + reason, [frame([
                "type": "response.incomplete", "response": [
                    "status": "incomplete", "incomplete_details": ["reason": reason]]
            ])], "Response ended incomplete (reason: \(reason))")
        }
        try await failure("incomplete without details", [frame(["type": "response.incomplete"])],
                          "Response ended incomplete (reason: unknown)")
        try await failure("top-level error is not swallowed", [frame([
            "error": ["message": "synthetic top-level failure"]
        ])], "synthetic top-level failure")

        let chatDelta = frame(["choices": [["delta": ["content": "chat"]]]])
        let chatUsage = frame(["usage": ["prompt_tokens": 9, "completion_tokens": 2,
                                        "prompt_tokens_details": ["cached_tokens": 3]]])
        let chat = try await success("Chat ignores Responses terminal and still waits for DONE", [
            chatDelta, terminal,
            frame(["choices": [["delta": [:], "finish_reason": "stop"]]]),
            chatDelta, chatUsage, "data: [DONE]",
            frame(["error": ["message": "must not read after DONE"]])
        ], ["started", "text:chat", "text:chat", "usage", "finished:nil"], chat: true)
        for case .usage(let usage) in chat.chunks {
            try check(usage.inputTokens == 6 && usage.outputTokens == 2
                      && usage.cacheReadInputTokens == 3, "Chat usage/cache parsing changed")
        }
        try await success("Chat EOF behavior unchanged", [chatDelta],
                          ["started", "text:chat"], chat: true, eof: true)
        try await success("normalized Trae retains its single finish reason", [
            chatDelta, frame(["choices": [["finish_reason": "length"]]]),
            chatUsage, "data: [DONE]"
        ], ["started", "text:chat", "finished:length", "usage"], chat: true, trae: true)

        announce("source errors and cancellation retain production error mapping")
        let sourceErrors: [Error] = [NSError(domain: NSURLErrorDomain, code: -1005), CancellationError()]
        for sourceError in sourceErrors {
            let (snapshot, session) = await run([delta("partial")], closeError: sourceError)
            try check(snapshot.labels == ["started", "text:partial"] && session.didInvalidate,
                      "source error incorrectly succeeded or failed cleanup")
            guard let error = snapshot.error as? LLMError else {
                throw Failure(message: "source error was swallowed")
            }
            if sourceError is CancellationError {
                guard case .cancelled = error else { throw Failure(message: "cancellation mapping changed") }
            } else {
                guard case .networkError = error else { throw Failure(message: "network mapping changed") }
            }
        }
        announce("consumer cancellation invalidates keep-open session")
        var feed: AsyncThrowingStream<String, Error>.Continuation!
        let input = AsyncThrowingStream<String, Error> { feed = $0 }
        let session = FakeSession(feed)
        let output = Probe().stream(FakeByteStream(lines: input, task: session.task), session: session)
        let consumer = Task { for try await _ in output {} }
        consumer.cancel()
        _ = await consumer.result
        try check(session.didInvalidate, "consumer cancellation cleanup missing")
        print("PASS: extracted production simple stream runtime cases (fake transport only)")
    }
}
'''


def harness():
    return (HARNESS.replace("__PUMP__", PUMP).replace("__HELPERS__", HELPERS)
            .replace("__LINES__", LINES) + "\n" + CHUNKS + "\n" + MAIN)


class StaticSourceChecks(unittest.TestCase):
    """Source assertions only: these do not execute Swift."""

    def test_completed_returns_without_another_line_read(self):
        terminal = between(PUMP, 'case "response.completed":', 'case "response.failed":')
        self.assertRegex(terminal, r'yield\(\.finished\(stopReason: "completed"\)\)\s*'
                         r'continuation\.finish\(\)\s*return')
        self.assertEqual(PUMP.count("self.parseResponsesAPIUsage(event)"), 1)
        self.assertLess(PUMP.index("self.parseResponsesAPIUsage(event)"),
                        PUMP.index('case "response.completed":'))

    def test_terminal_errors_are_thrown_and_mapped(self):
        failed = between(PUMP, 'case "response.failed":', 'case "response.incomplete":')
        incomplete = between(PUMP, 'case "response.incomplete":', 'default:')
        for fragment in ['response?["error"]', 'code == "server_error"',
                         'code == "rate_limit_exceeded"', 'throw LLMError.transientError(',
                         'throw LLMError.providerError(']:
            self.assertIn(fragment, failed)
        self.assertIn('response?["incomplete_details"]', incomplete)
        self.assertIn('throw LLMError.providerError(', incomplete)
        self.assertNotIn("try?", failed + incomplete)
        self.assertNotIn(".finished(", failed + incomplete)
        self.assertIn("continuation.finish(throwing: self.mapError(error))", PUMP)
        self.assertIn("if let llmError = error as? LLMError { return llmError }", HELPERS)

    def test_chat_done_delta_usage_and_trae_guards_still_present(self):
        chat = between(PUMP, "if self.usesChatCompletionsAPI {", "\n                            } else {")
        for fragment in ['delta["content"] as? String', 'self.parseChatCompletionsUsage(usage)',
                         'if isTrae,', 'choices.first?["finish_reason"] as? String']:
            self.assertIn(fragment, chat)
        self.assertNotIn("response.completed", chat)
        self.assertIn('if payload == "[DONE]" {', PUMP)
        self.assertIn('if !isTrae { continuation.yield(.finished(stopReason: nil)) }', PUMP)

    def test_cleanup_and_parser_sources_are_preserved(self):
        self.assertIn('let dataTask = byteStream.task', PUMP)
        executable = '\n'.join(line for line in PUMP.splitlines() if not line.lstrip().startswith('//'))
        self.assertRegex(executable, r'continuation\.onTermination = \{ termination in\s*'
                         r'if case \.cancelled = termination \{ NetCancelLog\.note\([^\n]+\) \}\s*'
                         r'LLMCancelGate\.shared\.enqueue\("openai\.stream\.end", afterHandshakeOf: dataTask\) \{\s*'
                         r'dataTask\.cancel\(\)\s*session\.finishTasksAndInvalidate\(\)\s*\}\s*\}')
        self.assertNotIn('func openStream(', PUMP)
        self.assertIn('line.hasPrefix("data:")', PUMP)
        self.assertIn('after.first == " " ? String(after.dropFirst()) : String(after)', PUMP)
        self.assertIn('type == "response.output_text.delta"', HELPERS)
        self.assertIn('type == "response.completed"', HELPERS)

    def test_nil_native_sink_and_cancellable_transport_fixture(self):
        code = harness()
        self.assertIn('nativeConsumption: consumption', PUMP)
        self.assertIn('let consumption: NativeBalanceConsumption? = nil\n' + PUMP, code)
        self.assertEqual(code.count(LINES), 1)
        self.assertIn('nativeConsumption: NativeBalanceConsumption?', LINES)
        self.assertIn('for try await line in bytes.lines', LINES)
        self.assertIn('continuation.yield(line)', LINES)
        self.assertIn('await Self.finishNativeBalanceRequest(nativeConsumption)', LINES)
        sink = between(HARNESS, '    static func finishNativeBalanceRequest(', '\n    func stream(')
        self.assertIn('guard case nil = nativeConsumption else {', sink)
        self.assertIn('fatalError("Offline simple-completion fixture requires nil native consumption")', sink)
        transport = between(HARNESS, 'final class FakeTransportTask:', 'final class FakeSession:')
        self.assertIn('func cancel() { input.finish(throwing: CancellationError()) }', transport)
        self.assertIn('let task: FakeTransportTask', transport)
        self.assertIn('let lines: AsyncThrowingStream<String, Error>', transport)
        self.assertEqual(code.count('FakeByteStream(lines: input, task: session.task)'), 2)
        self.assertNotIn('NativeBalanceRefreshCoordinator', code)

    def test_keep_open_completed_and_done_fixture(self):
        # Every terminal case, including nil-native Chat and TRAE, must end
        # the business stream without the test ever supplying transport EOF.
        completed_case = between(MAIN, 'let result = try await success(', 'let usages =')
        self.assertNotIn('eof:', completed_case)
        self.assertIn('eof: Bool = false', HARNESS)
        self.assertNotIn('eofAfterFinish', HARNESS + MAIN)
        self.assertNotIn('feed.finish()', between(HARNESS, 'for try await chunk in output {', 'catch {'))
        self.assertEqual(MAIN.count('eof: true'), 1)  # Existing Chat EOF-only case.
        self.assertIn('delta("must not read after terminal")', MAIN)
        self.assertIn('"must not read after DONE"', MAIN)

    def test_harness_extracts_production_instead_of_reimplementing_pump(self):
        code = harness()
        self.assertIn(PUMP, SOURCE)
        self.assertEqual(code.count(PUMP), 1)
        self.assertIn(HELPERS, code)
        for signature in ['    func parseResponsesAPIUsage(', '    func mapError(']:
            self.assertIn(method(signature), code)
        self.assertIn(CHUNKS, TYPES)
        self.assertNotIn("__PUMP__", code)
        self.assertNotIn("__HELPERS__", code)


class SwiftRuntimeChecks(unittest.TestCase):
    def test_actual_production_pump_with_keep_open_sse(self):
        swiftc = shutil.which("swiftc")
        if not swiftc:
            if REQUIRE_SWIFT:
                self.fail("swiftc required but unavailable; Swift runtime regression must not skip in CI")
            self.skipTest("swiftc unavailable: STATIC checks only; no Swift runtime/provider claim")
        with tempfile.TemporaryDirectory(prefix="openai-simple-completion-") as directory:
            directory = Path(directory)
            source = directory / "Regression.swift"
            executable = directory / "regression"
            source.write_text(harness())
            compiled = subprocess.run([
                swiftc, "-swift-version", "5", "-parse-as-library", str(source),
                str(PROVIDERS / "LLMError.swift"), "-o", str(executable)
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stdout + compiled.stderr)
            try:
                ran = subprocess.run([str(executable)], capture_output=True, text=True, timeout=30)
            except subprocess.TimeoutExpired as error:
                self.fail(f"Keep-open SSE pump stalled; no EOF should be needed: {error.stderr!r}")
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("PASS: extracted production simple stream runtime cases", ran.stdout)
            print(ran.stderr + ran.stdout, end="")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-swift", action="store_true",
                        help="fail instead of skipping when swiftc is missing (CI)")
    parser.add_argument("--emit-dir", type=Path,
                        help="write the byte-exact extracted Regression.swift for offline inspection")
    args, unittest_args = parser.parse_known_args()
    REQUIRE_SWIFT = args.require_swift
    if args.emit_dir is not None:
        args.emit_dir.mkdir(parents=True, exist_ok=True)
        emitted = args.emit_dir / "Regression.swift"
        emitted.write_text(harness())
        print(f"EMIT: {emitted} (not compiled or executed)", flush=True)
    print("Python checks are STATIC, not Swift runtime tests; all fixtures are offline.", flush=True)
    unittest.main(argv=[__file__, *unittest_args], verbosity=2)
