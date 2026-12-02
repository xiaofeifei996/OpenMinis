"""Compile unchanged production probe bodies with deterministic streaming fakes.

Unlike the scheduler harness's fixed-result producer, this tests the real plain
and agent-fallback measurements, including provider creation and empty deltas.
The streams deliberately never send EOF: the first text must finish the test.
"""
import argparse
import shutil
import subprocess
from pathlib import Path


def production_probes(source):
    start = source.index('    private func performLatencyProbe(')
    end = source.index('    /// All callers share one scheduler', start)
    return source[start:end]


def check_probe_contract(source):
    actual = production_probes(source)
    plain = actual[:actual.index('    private func probeViaAgentPath(')]
    compact = ''.join(plain.split())
    failure_path = plain[plain.index('        } catch {'):]
    checks = {
        'plain timeout classification is exclusively URLError.timedOut':
            'lettimedOut=(erroras?URLError)?.code==.timedOutletfailure=' in compact,
        'generic failures retain the default retry contract':
            'letfailure=LatencyProbe(seconds:nil,error:timedOut?"first-tokentimeout":msg)' in compact,
        'timeouts and throttles return before agent fallback':
            0 <= failure_path.find('if Self.isThrottle(failure) { return failure }')
            < failure_path.find('if timedOut { return failure }')
            < failure_path.find('await probeViaAgentPath('),
        'plain and agent paths measure from dispatch and ignore empty deltas':
            actual.count('Date().timeIntervalSince(start)') == 3
            and 'if case .text(let t) = chunk, !t.isEmpty {' in plain
            and 'if case .textDelta(let t) = event, !t.isEmpty {' in actual
            and 'if case .thinkingDelta(let t) = event, !t.isEmpty {' in actual,
        'agent fallback preserves URL timeout and HTTP 429 handling':
            'if (error as? URLError)?.code == .timedOut {' in actual
            and 'return Self.isThrottle(failure) ? failure : nil' in actual,
    }
    for name, passed in checks.items():
        print(('PASS' if passed else 'FAIL') + ': ' + name, flush=True)
    assert all(checks.values())


def run_probe_clock_test(source, harness, tmp):
    actual = production_probes(source)
    start = harness.index('    private func performLatencyProbe(')
    end = harness.index('    private func readLatencyCache()', start)
    program = harness[:start] + actual + harness[end:]
    program = program.replace('struct TestLog { func info(_ text: String) {} }',
                              'struct TestLog { func info(_ text: String) {}\n'
                              'func warning(_ text: String) {} }')
    program += r'''
extension ModelEntry { var model: Self { self } }
enum Role { case user }
struct LLMMessage { let role: Role; let content: String }
enum LLMStreamChunk: Sendable { case text(String) }
enum AgentPart { case text(String) }
struct AgentMessage { let role: Role; let parts: [AgentPart] }
enum AgentEvent: Sendable { case textDelta(String), thinkingDelta(String) }
enum Thinking { case off }
enum OpenCodeChannel { static func oneOffSessionId() -> String { "clock-test" } }
struct EnvelopeError: LocalizedError { var errorDescription: String? { "400 param model unsupport" } }
struct RateLimitError: LocalizedError { var errorDescription: String? { "HTTP 429 rate limited" } }
struct TimeoutTextError: LocalizedError { var errorDescription: String? { "request timeout" } }
@MainActor enum ProbeNetwork {
    static var failPlain = false
    static var emptyPlain = false
    static var reasoningAgent = false
    static var emptyAgent = false
    static var plainError: Error = EnvelopeError()
    static var agentCalls = 0
    static var tokenAt: Date?
    static func stream<T: Sendable>(_ empty: T, _ token: T) -> AsyncThrowingStream<T, Error> {
        AsyncThrowingStream { continuation in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 100_000_000)
                continuation.yield(empty)
                try? await Task.sleep(nanoseconds: 100_000_000)
                tokenAt = Date()
                continuation.yield(token)
                // No EOF: production must return on the first nonempty text.
            }
        }
    }
}
@MainActor struct PlainProvider {
    func streamMessage(messages: [LLMMessage], systemPrompt: String?, maxTokens: Int,
                       temperature: Double) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        if ProbeNetwork.failPlain {
            try await Task.sleep(nanoseconds: 80_000_000)
            throw ProbeNetwork.plainError
        }
        if ProbeNetwork.emptyPlain {
            return AsyncThrowingStream { $0.yield(.text("")); $0.finish() }
        }
        return ProbeNetwork.stream(.text(""), .text("hi"))
    }
}
@MainActor enum LLMProviderFactory {
    static func makeProbeProvider(for entry: ModelEntry, sessionId: String?) async throws -> PlainProvider {
        try await Task.sleep(nanoseconds: 50_000_000)
        return PlainProvider()
    }
}
@MainActor struct AgentProvider {
    func streamAgentMessageClamped(messages: [AgentMessage], systemPrompt: String?, tools: [String],
                                  maxTokens: Int, thinkingLevel: Thinking) async throws -> AsyncThrowingStream<AgentEvent, Error> {
        ProbeNetwork.agentCalls += 1
        if ProbeNetwork.emptyAgent {
            return AsyncThrowingStream { $0.yield(.thinkingDelta("")); $0.finish() }
        }
        if ProbeNetwork.reasoningAgent {
            return ProbeNetwork.stream(.thinkingDelta(""), .thinkingDelta("reasoning"))
        }
        return ProbeNetwork.stream(.textDelta(""), .textDelta("hi"))
    }
}
@MainActor enum AIChatViewModel {
    static func makeAgentProvider(for entry: ModelEntry, sessionId: String?) async -> AgentProvider {
        try? await Task.sleep(nanoseconds: 50_000_000)
        return AgentProvider()
    }
}
@main struct ProbeClockRegression {
    @MainActor static func main() async throws {
        for fallback in [false, true] {
            ProbeNetwork.failPlain = fallback
            ProbeNetwork.agentCalls = 0
            ProbeNetwork.tokenAt = nil
            let optimizer = ChatOptimizer()
            optimizer.catalog = [ModelEntry(id: "clock", providerInstanceId: "A")]
            let leaf = optimizer.latencyState.entry(id: "clock")
            var startedAt: Date?
            let subscription = leaf.$result.sink { result in
                if result.phase == .running { startedAt = Date() }
            }
            let begin = Date()
            await optimizer.speedTestAll(sessionId: nil, perEntryTimeout: 2, includeAllAccounts: true)
            let measured = leaf.result.seconds!
            let tokenElapsed = ProbeNetwork.tokenAt!.timeIntervalSince(startedAt!)
            assert(leaf.result.phase == .finished && leaf.result.error == nil)
            assert(abs(measured - tokenElapsed) < 0.05)
            assert(measured >= (fallback ? 0.35 : 0.24))
            assert(Date().timeIntervalSince(begin) < 1.5)
            assert(ProbeNetwork.agentCalls == (fallback ? 1 : 0))
            assert(leaf.result.seconds == measured)
            withExtendedLifetime(subscription) {}
            print("PASS: unchanged production \(fallback ? "fallback" : "plain") probe starts at dispatch, includes setup/empty deltas, returns at first text without EOF (\(measured)s)")
        }
        // Empty plain EOF must retry once; reasoning-only output is also live.
        ProbeNetwork.failPlain = false
        ProbeNetwork.emptyPlain = true
        for reasoning in [false, true] {
            ProbeNetwork.reasoningAgent = reasoning
            ProbeNetwork.agentCalls = 0
            ProbeNetwork.tokenAt = nil
            let optimizer = ChatOptimizer()
            let begin = Date()
            let result = await optimizer.measureLatency(
                entry: ModelEntry(id: "empty-plain", providerInstanceId: "A"),
                sessionId: nil, timeout: 2)
            assert(result.seconds != nil && result.error == nil)
            assert(ProbeNetwork.agentCalls == 1)
            assert(abs(result.seconds! - ProbeNetwork.tokenAt!.timeIntervalSince(begin)) < 0.05)
            assert(result.seconds! >= 0.29 && Date().timeIntervalSince(begin) < 1.5)
            print("PASS: empty plain EOF recovers via first nonempty \(reasoning ? "reasoning" : "text") delta without waiting for agent EOF")
        }
        ProbeNetwork.emptyAgent = true
        ProbeNetwork.agentCalls = 0
        let emptyResult = await ChatOptimizer().measureLatency(
            entry: ModelEntry(id: "both-empty", providerInstanceId: "A"),
            sessionId: nil, timeout: 2)
        assert(emptyResult.seconds == nil && emptyResult.error == "no text returned")
        assert(ProbeNetwork.agentCalls == 1)
        print("PASS: two empty streams never fabricate latency or success")
        ProbeNetwork.emptyPlain = false
        ProbeNetwork.reasoningAgent = false
        ProbeNetwork.emptyAgent = false

        let cases: [(Error, Bool, String)] = [
            (URLError(.timedOut), true, "first-token timeout"),
            (RateLimitError(), false, "HTTP 429 rate limited"),
            (CancellationError(), false, "cancelled")
        ]
        for (error, timedOut, message) in cases {
            ProbeNetwork.failPlain = true
            ProbeNetwork.plainError = error
            ProbeNetwork.agentCalls = 0
            let optimizer = ChatOptimizer()
            let entry = ModelEntry(id: "no-replay", providerInstanceId: "A")
            let result = await optimizer.measureLatency(entry: entry, sessionId: nil, timeout: 2)
            assert(result.seconds == nil && result.isTimeout == timedOut)
            assert(result.error == message)
            assert(result.retryAllowed && ProbeNetwork.agentCalls == 0)
        }
        print("PASS: production probe uses generic URL timeout, HTTP 429 and cancellation failures without agent replay; default retry contract remains")

        // An error mentioning timeout is not a URL timeout; like the Raccoon
        // envelope mismatch, it must still be eligible for the agent path.
        let recoveryErrors: [Error] = [EnvelopeError(), TimeoutTextError()]
        for error in recoveryErrors {
            ProbeNetwork.failPlain = true
            ProbeNetwork.plainError = error
            ProbeNetwork.agentCalls = 0
            let optimizer = ChatOptimizer()
            let result = await optimizer.measureLatency(
                entry: ModelEntry(id: "agent-recovery", providerInstanceId: "A"), sessionId: nil, timeout: 2)
            assert(result.seconds != nil && result.error == nil && !result.isTimeout)
            assert(result.retryAllowed && ProbeNetwork.agentCalls == 1)
        }
        print("PASS: Raccoon-style envelope mismatch and arbitrary timeout text retain generic agent recovery")
    }
}
'''
    swift = tmp / 'ProbeClockRegression.swift'
    binary = tmp / 'probe-clock-regression'
    swift.write_text(program)
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', str(swift), '-o', str(binary)],
                   check=True, timeout=90)
    subprocess.run([str(binary)], check=True, timeout=15)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--static-only', action='store_true',
                        help='check production probe contracts without compiling Swift')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    source = (root / 'src/ios/Agent/Chat/ChatOptimizer.swift').read_text()
    check_probe_contract(source)
    if args.static_only or not shutil.which('swiftc'):
        print('SKIP: Swift probe runtime (static-only requested or swiftc unavailable)')
    else:
        # The parent harness supplies the extracted cache/policy/scheduler types
        # and invokes run_probe_clock_test; this module does not duplicate them.
        subprocess.run(['python3', str(root / 'scripts/test_speedtest_regression.py')], check=True)
