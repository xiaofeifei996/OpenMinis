"""Compile exact native Quick Test text/fallback methods with bounded fake streams.

The scheduler fixture is not evidence of canonical reply semantics. This harness
extracts the real TestSession text case and helpers plus the ChatOptimizer bridge;
only providers, catalog and unavailable Apple UI types are fakes. No network.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
import traceback
from pathlib import Path

QUICK_PATH = 'src/ios/Views/Providers/ModelQuickTestSheet.swift'
OPTIMIZER_PATH = 'src/ios/Agent/Chat/ChatOptimizer.swift'


class Evidence:
    """Write-through evidence: a missing/failed process can never become a pass.

    Every invocation starts a fresh manifest; logs are overwritten, never inferred
    from a previous build directory. Return codes are actual subprocess values;
    None means no exit code was obtained (not run, launch failure or timeout).
    """
    def __init__(self, directory, root, args):
        self.directory = Path(directory).resolve()
        self.directory.mkdir(parents=True, exist_ok=True)
        self.root = Path(root)
        self.data = {
            'schema_version': 1, 'static_only': args.static_only,
            'require_swift': args.require_swift, 'swiftc': shutil.which('swiftc'),
            'static_contracts_passed': False, 'runtime_executed': False,
            'runtime_success': False, 'success': False, 'failure': None,
            'processes': {}, 'sources': {}, 'fragments': [], 'artifacts': {},
            'mutations': {}, 'runtime_pass_count': 0,
            'scope': 'Exact production extraction + fake providers; no real network/models; not iOS device validation',
        }
        self.flush()

    def flush(self):
        target = self.directory / 'manifest.json'
        temporary = self.directory / 'manifest.json.tmp'
        temporary.write_text(json.dumps(self.data, indent=2, ensure_ascii=False) + '\n')
        os.replace(temporary, target)

    def source(self, relative):
        path = self.root / relative
        raw = path.read_bytes()
        self.data['sources'][relative] = {
            'path': relative, 'absolute_path': str(path.resolve()),
            'sha256': hashlib.sha256(raw).hexdigest(), 'bytes': len(raw),
        }
        self.flush()

    def fragment(self, name, relative, whole, fragment, artifacts):
        # Verbatim text and UTF-8 byte offsets, full (not abbreviated) digest.
        offset = whole.index(fragment)
        self.data['fragments'].append({
            'name': name, 'path': relative,
            'start_line': whole[:offset].count('\n') + 1,
            'end_line': whole[:offset + len(fragment)].count('\n') + 1,
            'start_byte': len(whole[:offset].encode()),
            'end_byte': len(whole[:offset + len(fragment)].encode()),
            'sha256': hashlib.sha256(fragment.encode()).hexdigest(),
            'artifacts': artifacts,
        })
        self.flush()

    def artifact(self, name, text):
        path = self.directory / name
        path.write_text(text)
        self.data['artifacts'][name] = {
            'path': str(path), 'sha256': hashlib.sha256(path.read_bytes()).hexdigest(),
            'bytes': path.stat().st_size,
        }
        self.flush()
        return path

    def command(self, name, command, timeout):
        stdout_path = self.directory / (name + '.stdout.log')
        stderr_path = self.directory / (name + '.stderr.log')
        record = {'command': [str(arg) for arg in command], 'executed': False,
                  'returncode': None, 'success': False, 'timed_out': False,
                  'stdout': str(stdout_path), 'stderr': str(stderr_path),
                  'pass_count': 0}
        self.data['processes'][name] = record
        self.flush()
        started = time.monotonic()
        # File redirection preserves partial output even if a process hangs.
        with stdout_path.open('wb') as out, stderr_path.open('wb') as err:
            try:
                result = subprocess.run(command, stdout=out, stderr=err, timeout=timeout)
                record.update(executed=True, returncode=result.returncode,
                              success=result.returncode == 0)
            except subprocess.TimeoutExpired as exc:
                record.update(executed=True, timed_out=True, error=str(exc))
            except OSError as exc:
                record['error'] = repr(exc)
        record['duration_seconds'] = time.monotonic() - started
        stdout = stdout_path.read_text(errors='replace')
        stderr = stderr_path.read_text(errors='replace')
        record['pass_count'] = sum(line.startswith('PASS:') for line in stdout.splitlines())
        if '.run' in name and not name.startswith('mutant-'):
            self.data['runtime_executed'] |= record['executed']
            self.data['runtime_pass_count'] += record['pass_count']
        self.flush()
        if stdout:
            print(stdout, end='', flush=True)
        if stderr:
            print(stderr, end='', file=sys.stderr, flush=True)
        return record

    def require(self, name, command, timeout, marker=None):
        record = self.command(name, command, timeout)
        if not record['success']:
            raise RuntimeError(f'{name} failed: returncode={record["returncode"]}, '
                               f'timed_out={record["timed_out"]}; see persisted logs')
        if marker and marker not in Path(record['stdout']).read_text(errors='replace'):
            record['success'] = False
            self.flush()
            raise RuntimeError(f'{name} omitted required completion marker: {marker}')
        return record


def declaration(source, marker):
    """Return a declaration verbatim, balancing braces outside strings/comments."""
    source = source[source.index(marker):]
    start = 0
    # Mask lexemes without moving offsets. Only scan this declaration's suffix:
    # unrelated earlier multiline Swift literals must not affect its lexer state.
    masked = re.sub(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"',
                    lambda m: ' ' * len(m.group()), source)
    opening = masked.index('{', start)
    depth = 0
    for index in range(opening, len(source)):
        if masked[index] == '{':
            depth += 1
        elif masked[index] == '}':
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise AssertionError('Unbalanced production declaration: ' + marker)


def production_probes(source):
    return declaration(source, '    private func performLatencyProbe(')


def native_fragments(quick):
    perform = declaration(quick, '    private static func performTest(')
    text_case = perform[perform.index('        case .text:'):perform.index('        case .imageGen:')]
    markers = ['    struct TextLatencyMeasurement', '    static func measureTextLatency(',
               '    static func quickTestSessionId()', '    static func quickTestProvider(',
               '    private static func performTextProbe(', '    private static func performAgentTextProbe(',
               '    enum QuickTestError:']
    pieces = [declaration(quick, marker) for marker in markers]
    return pieces, text_case


def check_probe_contract(source, quick=None):
    if quick is None:
        quick = (Path(__file__).resolve().parents[1] / QUICK_PATH).read_text()
    actual = production_probes(source)
    pieces, text_case = native_fragments(quick)
    measurement = pieces[1]
    text_probe, agent_probe = pieces[4:6]
    measure = declaration(source, '    func measureLatency(')
    ui = declaration(quick, '    func runAll()')
    checks = {
        'batch bridge calls canonical Quick Test completion with original dispatch start':
            'TestSession.measureTextLatency(entry: entry, startedAt: start)' in actual
            and 'seconds: measurement.elapsed' in actual
            and 'probeViaAgentPath(' not in source and 'streamMessage(' not in actual,
        'canonical measurement uses native private text path, rejects emptiness/cancellation, and has no publication side effects':
            'performTest(.text, entry: entry)' in measurement
            and 'Task.checkCancellation()' in measurement
            and 'trimmingCharacters(in: .whitespacesAndNewlines)' in measurement
            and 'throw QuickTestError.emptyReply' in measurement
            and 'Date().timeIntervalSince(start)' in measurement
            and not any(token in measurement for token in ['performTestStatic', 'recordSuccessful', 'recordFailed',
                                                           'NotificationCenter', 'textValidationRevisions', 'latencyState']),
        'Quick Test UI consumes same measured text and elapsed directly':
            'Self.measureTextLatency(entry: entry, startedAt: start)' in ui
            and 'state = .text(measurement.text)' in ui
            and 'run.elapsed = measurement.elapsed' in ui,
        'native text switch preserves plain/empty/error fallback and cancellation':
            'performTextProbe(entry: entry)' in text_case
            and text_case.count('performAgentTextProbe(entry: entry)') == 2
            and 'error is CancellationError' in text_case and 'Task.checkCancellation()' in text_case,
        'native plain and agent loops accumulate complete streams without an early token return':
            'for try await chunk in stream' in text_probe
            and 'accumulated += delta' in text_probe and 'return accumulated' in text_probe
            and 'provider.sendMessage(' in text_probe
            and 'for try await event in stream' in agent_probe
            and 'accumulated += delta' in agent_probe and 'sawReasoning' in agent_probe
            and all('return' not in declaration(fragment, loop) for fragment, loop in [
                (text_probe, '            for try await chunk in stream'),
                (agent_probe, '        for try await event in stream')]),
        'native cancellation guards entry, both async factories, response and empty fallback boundaries':
            text_probe.index('Task.checkCancellation()') < text_probe.index('quickTestProvider(for: entry)')
            and text_probe.index('Task.checkCancellation()', text_probe.index('let provider ='))
                < text_probe.index('let messages =')
            and text_probe.index('Task.checkCancellation()', text_probe.index('let resp ='))
                < text_probe.index('return resp.text')
            and agent_probe.index('Task.checkCancellation()') < agent_probe.index('makeAgentProvider(')
            and agent_probe.index('Task.checkCancellation()', agent_probe.index('let provider ='))
                < agent_probe.index('streamAgentMessageClamped(')
            and text_case.index('Task.checkCancellation()', text_case.index('let plain ='))
                < text_case.index('if plain.trimmingCharacters'),
        'default native completion has no extra timer; explicit deadline and legacy timeout badge survive':
            'var timeout: TimeInterval? { nil }' in source
            and 'if let deadline' in measure and 'race.timer = Task' in measure
            and 'error == "first-token timeout"' in source,
        'completed-response cache is isolated from historical first-token results':
            '"chatOptimizer.latencyCache.completedResponse.v1"' in source,
    }
    for name, passed in checks.items():
        print(('PASS' if passed else 'FAIL') + ': ' + name, flush=True)
    assert all(checks.values()), 'Native completion contract failed'
    for path, whole, fragment in [(OPTIMIZER_PATH, source, actual)] + [
            (QUICK_PATH, quick, fragment) for fragment in pieces + [text_case]]:
        line = whole[:whole.index(fragment)].count('\n') + 1
        print(f'EXTRACT: {path}:{line}-{line + fragment.count(chr(10))} '
              f'sha256={hashlib.sha256(fragment.encode()).hexdigest()[:16]}', flush=True)


def build_probe_clock_program(source, harness):
    quick = (Path(__file__).resolve().parents[1] / QUICK_PATH).read_text()
    pieces, text_case = native_fragments(quick)
    start = harness.index('    private func performLatencyProbe(')
    end = harness.index('    private func readLatencyCache()', start)
    program = harness[:start] + production_probes(source) + '\n' + harness[end:]
    program = program.replace('struct TestLog { func info(_ text: String) {} }',
                              'struct TestLog { func info(_ text: String) {}\n'
                              'func warning(_ text: String) {} }')
    program += '\n@MainActor final class TestSession {\n' + '\n'.join(pieces)
    # Only the enclosing switch/function is synthetic: the .text case remains
    # byte-for-byte identical, and image/audio cases are deliberately excluded.
    program += ('\n    private static func performTest(_ kind: ModelQuickTestSheet.Kind, '
                'entry: ModelEntry) async throws -> TestRun.State {\n'
                '        switch kind {\n' + text_case + '\n        }\n    }\n}\n')
    program += FAKE_PROVIDERS + CLOCK_TESTS
    return program


FIRST_TOKEN_MARKER = 'NATIVE_FIRST_TOKEN_RETURNED_BEFORE_EOF'


def first_token_mutants(program, quick):
    """Change exactly one production loop; retain the entire positive program.

    These source checks are NOT runtime mutation evidence. A runtime kill below
    additionally requires successful compilation and the specific precondition.
    """
    pieces, _ = native_fragments(quick)
    result = {}
    for name, fragment, loop_marker in [
            ('plain-first-token', pieces[4], '            for try await chunk in stream'),
            ('agent-first-text', pieces[5], '        for try await event in stream')]:
        loop = declaration(fragment, loop_marker)
        assert 'return' not in loop
        needle = 'accumulated += delta'
        assert loop.count(needle) == 1 and program.count(fragment) == 1
        changed_loop = loop.replace(needle, needle + '\n                if !accumulated.isEmpty { return accumulated }')
        changed_fragment = fragment.replace(loop, changed_loop)
        mutant = program.replace(fragment, changed_fragment)
        assert mutant != program and 'return accumulated' in declaration(changed_fragment, loop_marker)
        # All surrounding native code/fakes/tests remain identical.
        assert mutant.replace(changed_fragment, fragment) == program
        result[name] = mutant
    return result


def run_probe_clock_test(source, harness, tmp, evidence=None, program=None):
    program = program if program is not None else build_probe_clock_program(source, harness)
    if evidence is None:
        raise ValueError('Evidence recorder required (use parent --emit-dir)')
    swift = evidence.artifact('ProbeClockRegression.swift', program)
    binary = tmp / 'probe-clock-regression'
    evidence.require('native-clock.compile', [evidence.data['swiftc'], '-swift-version', '5',
                     '-parse-as-library', str(swift), '-o', str(binary)], 90)
    evidence.require('native-clock.run', [str(binary)], 30,
                     'PASS: native completed-response clock regressions (no real models/network)')
    quick = (Path(__file__).resolve().parents[1] / QUICK_PATH).read_text()
    for name, mutant in first_token_mutants(program, quick).items():
        mutation = evidence.data['mutations'][name]
        mutated_swift = evidence.artifact('Mutant-' + name + '.swift', mutant)
        mutated_binary = tmp / ('mutant-' + name)
        compile_record = evidence.command('mutant-' + name + '.compile',
            [evidence.data['swiftc'], '-swift-version', '5', '-parse-as-library',
             str(mutated_swift), '-o', str(mutated_binary)], 90)
        mutation['compile_success'] = compile_record['success']
        evidence.flush()
        # A compiler error must fail CI, never count as killing the mutant.
        if not compile_record['success']:
            raise RuntimeError('Negative control did NOT compile: ' + name)
        run_record = evidence.command('mutant-' + name + '.run', [str(mutated_binary)], 30)
        output = ''.join(Path(run_record[key]).read_text(errors='replace') for key in ['stdout', 'stderr'])
        mutation.update(runtime_executed=run_record['executed'],
                        runtime_returncode=run_record['returncode'],
                        observed_pass_count=run_record['pass_count'],
                        expected_marker_found=FIRST_TOKEN_MARKER in output)
        mutation['runtime_killed'] = (run_record['executed'] and not run_record['timed_out']
            and run_record['returncode'] is not None and run_record['returncode'] != 0
            and FIRST_TOKEN_MARKER in output)
        evidence.flush()
        if not mutation['runtime_killed']:
            raise RuntimeError('Negative control did NOT fail at first-token precondition: ' + name)
        print('PASS: compiled runtime negative control rejected at ' + FIRST_TOKEN_MARKER + ': ' + name)


FAKE_PROVIDERS = r'''
extension ModelEntry { var model: Self { self } }
extension ChatOptimizer {
    var clockValidationRevisions: [String: UInt] { textValidationRevisions }
}
enum ModelQuickTestSheet { enum Kind { case text } }
enum TestRun { enum State { case text(String) } }
func AppLocalized(_ value: String) -> String { value }
let qtLog = TestLog()
enum Role { case user }
struct LLMMessage { let role: Role; let content: String }
struct LLMResponse { let text: String }
enum LLMStreamChunk: Sendable { case text(String) }
enum AgentPart { case text(String) }
struct AgentMessage { let role: Role; let parts: [AgentPart] }
enum AgentEvent: Sendable { case textDelta(String), thinkingDelta(String) }
enum Thinking { case off }
enum OpenCodeChannel { static func oneOffSessionId() -> String { UUID().uuidString } }
enum ProviderType { case ordinary, workBuddyChina, workBuddyAI }
struct FakeInstance { let providerType: ProviderType }
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    func instance(for id: String) -> FakeInstance? { FakeInstance(providerType: ProbeNetwork.providerType) }
}
struct EnvelopeError: LocalizedError { var errorDescription: String? { "400 param model unsupport" } }
struct RateLimitError: LocalizedError { var errorDescription: String? { "HTTP 429 rate limited" } }
struct PartialError: LocalizedError { var errorDescription: String? { "EOF failed after partial text" } }
@MainActor protocol LLMProvider {
    func streamMessage(messages: [LLMMessage], systemPrompt: String?, maxTokens: Int,
                       temperature: Double?) async throws -> AsyncThrowingStream<LLMStreamChunk, Error>
    func sendMessage(messages: [LLMMessage], systemPrompt: String?, maxTokens: Int,
                     temperature: Double?) async throws -> LLMResponse
}
@MainActor enum ProbeNetwork {
    enum Mode { case full, empty, openError, partialError, reasoning, cancelled, rateLimited, timedOut }
    static var plainMode: Mode = .full
    static var agentMode: Mode = .full
    static var providerType: ProviderType = .ordinary
    static var firstAt: Date?
    static var eofAt: Date?
    static var plainEOF: Date?
    static var factoryAt: Date?
    static var factoryDone: Date?
    static var agentCalls = 0
    static var providerCalls = 0
    static var completed = false
    static var terminated = 0
    static var agentFactoryCalls = 0
    static var holdPlainFactory = false
    static var holdPlainSend = false
    static var holdAgentFactory = false
    static var cancelledAtBoundaryReturn = false
    static var plainFactoryGate: CheckedContinuation<Void, Never>?
    static var plainSendGate: CheckedContinuation<Void, Never>?
    static var agentFactoryGate: CheckedContinuation<Void, Never>?
    static func reset(_ plain: Mode = .full, _ agent: Mode = .full,
                      type: ProviderType = .ordinary) {
        plainMode = plain; agentMode = agent; providerType = type
        firstAt = nil; eofAt = nil; plainEOF = nil; factoryAt = nil; factoryDone = nil
        agentCalls = 0; providerCalls = 0; completed = false; agentFactoryCalls = 0
        precondition(plainFactoryGate == nil && plainSendGate == nil && agentFactoryGate == nil)
        holdPlainFactory = false; holdPlainSend = false; holdAgentFactory = false
        cancelledAtBoundaryReturn = false
    }
    static func stream<T: Sendable>(mode: Mode, empty: T, first: T, last: T,
                                    agent: Bool) -> AsyncThrowingStream<T, Error> {
        AsyncThrowingStream { continuation in
            let producer = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: 20_000_000)
                    continuation.yield(empty)
                    if mode != .empty {
                        firstAt = Date()
                        continuation.yield(first)
                    }
                    try await Task.sleep(nanoseconds: 100_000_000)
                    if mode == .partialError { throw PartialError() }
                    if mode == .cancelled { throw CancellationError() }
                    if mode != .empty { continuation.yield(last) }
                    try await Task.sleep(nanoseconds: 30_000_000)
                    eofAt = Date()
                    if !agent { plainEOF = eofAt }
                    continuation.finish()
                } catch {
                    eofAt = Date()
                    if !agent { plainEOF = eofAt }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }
}
@MainActor struct PlainProvider: LLMProvider {
    func streamMessage(messages: [LLMMessage], systemPrompt: String?, maxTokens: Int,
                       temperature: Double?) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        ProbeNetwork.providerCalls += 1
        precondition(maxTokens == 128 && temperature == nil)
        if ProbeNetwork.plainMode == .openError { throw EnvelopeError() }
        if ProbeNetwork.plainMode == .rateLimited { throw RateLimitError() }
        if ProbeNetwork.plainMode == .timedOut { throw URLError(.timedOut) }
        return ProbeNetwork.stream(mode: ProbeNetwork.plainMode, empty: .text(""),
                                   first: .text(" hello"), last: .text(" world "), agent: false)
    }
    func sendMessage(messages: [LLMMessage], systemPrompt: String?, maxTokens: Int,
                     temperature: Double?) async throws -> LLMResponse {
        if ProbeNetwork.holdPlainSend {
            ProbeNetwork.providerCalls += 1
            // Intentionally ignores caller cancellation and returns empty.
            await withCheckedContinuation { ProbeNetwork.plainSendGate = $0 }
            ProbeNetwork.cancelledAtBoundaryReturn = Task.isCancelled
            return LLMResponse(text: "")
        }
        let stream = try await streamMessage(messages: messages, systemPrompt: systemPrompt,
                                             maxTokens: maxTokens, temperature: temperature)
        var text = ""
        for try await chunk in stream { if case .text(let delta) = chunk { text += delta } }
        return LLMResponse(text: text)
    }
}
@MainActor enum LLMProviderFactory {
    static func makeProbeProvider(for entry: ModelEntry, sessionId: String?) async throws -> any LLMProvider {
        precondition(sessionId?.isEmpty == false)
        ProbeNetwork.factoryAt = Date()
        if ProbeNetwork.holdPlainFactory {
            // A provider factory can return despite cancellation.
            await withCheckedContinuation { ProbeNetwork.plainFactoryGate = $0 }
            ProbeNetwork.cancelledAtBoundaryReturn = Task.isCancelled
        } else {
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        ProbeNetwork.factoryDone = Date()
        return PlainProvider()
    }
}
@MainActor struct AgentProvider {
    func streamAgentMessageClamped(messages: [AgentMessage], systemPrompt: String?, tools: [String],
                                  maxTokens: Int, thinkingLevel: Thinking) async throws -> AsyncThrowingStream<AgentEvent, Error> {
        precondition(maxTokens == 128 && tools.isEmpty)
        ProbeNetwork.agentCalls += 1
        if ProbeNetwork.agentMode == .openError { throw EnvelopeError() }
        if ProbeNetwork.agentMode == .rateLimited { throw RateLimitError() }
        if ProbeNetwork.agentMode == .timedOut { throw URLError(.timedOut) }
        ProbeNetwork.eofAt = nil
        let reasoning = ProbeNetwork.agentMode == .reasoning
        return ProbeNetwork.stream(mode: ProbeNetwork.agentMode, empty: .textDelta(""),
            first: reasoning ? .thinkingDelta("reason") : .textDelta(" hello"),
            last: reasoning ? .thinkingDelta(" more") : .textDelta(" world "), agent: true)
    }
}
@MainActor enum AIChatViewModel {
    static func makeAgentProvider(for entry: ModelEntry, sessionId: String?) async -> AgentProvider {
        precondition(sessionId?.isEmpty == false)
        ProbeNetwork.agentFactoryCalls += 1
        if ProbeNetwork.holdAgentFactory {
            await withCheckedContinuation { ProbeNetwork.agentFactoryGate = $0 }
            ProbeNetwork.cancelledAtBoundaryReturn = Task.isCancelled
        } else {
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        return AgentProvider()
    }
}
'''

CLOCK_TESTS = r'''
@main struct ProbeClockRegression {
    @MainActor static func waitFor(_ label: String, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !predicate() {
            precondition(Date() < deadline, "bounded fake timed out: \(label)")
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
    @MainActor static func assertClock(_ elapsed: TimeInterval, start: Date) {
        let eof = ProbeNetwork.eofAt!
        precondition(abs(elapsed - eof.timeIntervalSince(start)) < 0.05,
                     "elapsed must include provider creation and every fallback from the same start")
        precondition(elapsed - ProbeNetwork.firstAt!.timeIntervalSince(start) >= 0.10,
                     "first text must not finish the measurement")
        precondition(ProbeNetwork.factoryAt! >= start && ProbeNetwork.factoryDone! > start)
    }
    @MainActor static func cancellationBoundary(_ stage: Int, batch: Bool) async throws {
        ProbeNetwork.reset(stage == 2 ? .openError : .empty)
        ProbeNetwork.holdPlainFactory = stage == 0
        ProbeNetwork.holdPlainSend = stage == 1
        ProbeNetwork.holdAgentFactory = stage == 2
        let entry = ModelEntry(id: "cancel-boundary", providerInstanceId: "A")
        let optimizer = ChatOptimizer()
        let before = optimizer.latencyState.cache
        let revision = optimizer.clockValidationRevisions
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: ChatOptimizer.latencyUpdatedNotification, object: nil, queue: nil) { _ in
                notifications += 1
            }
        defer { NotificationCenter.default.removeObserver(observer) }
        let task = Task { @MainActor in
            if batch {
                let value = await optimizer.measureLatency(entry: entry, sessionId: nil)
                precondition(value.seconds == nil && value.error == "cancelled",
                             "boundary cancellation cannot be a batch success/failure")
            } else {
                do {
                    _ = try await TestSession.measureTextLatency(entry: entry)
                    preconditionFailure("cancelled native boundary must throw")
                } catch {
                    precondition(error is CancellationError,
                                 "cancelled native boundary must preserve cancellation")
                }
            }
        }
        try await waitFor("uncooperative boundary \(stage)") {
            switch stage {
            case 0: return ProbeNetwork.plainFactoryGate != nil
            case 1: return ProbeNetwork.plainSendGate != nil
            default: return ProbeNetwork.agentFactoryGate != nil
            }
        }
        task.cancel()
        // The batch cancellation handler schedules cancellation of its native
        // child on MainActor. Observe that winner before releasing the factory;
        // do not assume actor job ordering propagates cancel synchronously.
        if batch { await task.value }
        // Resume ONLY after cancel: these fakes deliberately do not cooperate.
        switch stage {
        case 0:
            let gate = ProbeNetwork.plainFactoryGate!
            ProbeNetwork.plainFactoryGate = nil; gate.resume()
        case 1:
            let gate = ProbeNetwork.plainSendGate!
            ProbeNetwork.plainSendGate = nil; gate.resume()
        default:
            let gate = ProbeNetwork.agentFactoryGate!
            ProbeNetwork.agentFactoryGate = nil; gate.resume()
        }
        await task.value
        // The batch race may return before its child: observe full drain before
        // checking network counters, otherwise a late request could be hidden.
        try await waitFor("cancelled boundary fully drains") { optimizer.activeCount == 0 }
        precondition(ProbeNetwork.providerCalls == (stage == 0 ? 0 : 1),
                     "cancelled factory must not open the plain network")
        precondition(ProbeNetwork.agentFactoryCalls == (stage == 2 ? 1 : 0)
                     && ProbeNetwork.agentCalls == 0,
                     "cancelled empty/factory must not open fallback/agent network")
        precondition(optimizer.latencyState.cache.entries == before.entries
                     && optimizer.latencyState.cache.errors == before.errors
                     && optimizer.clockValidationRevisions == revision && notifications == 0,
                     "cancelled boundary cannot publish/cache/increment validation")
        precondition(ProbeNetwork.cancelledAtBoundaryReturn,
                     "fake must really return after cancellation, not before it")
        if stage == 0 { precondition(ProbeNetwork.factoryDone != nil) }
        let labels = ["ordinary factory ignores cancellation then returns empty-capable provider: no network/fallback",
                      "ordinary send returns empty after cancellation: no agent fallback",
                      "agent factory returns provider after cancellation: no agent network"]
        print("PASS: exact native \(batch ? "batch" : "canonical") \(labels[stage])")
    }
    @MainActor static func main() async throws {
        let entry = ModelEntry(id: "clock", providerInstanceId: "A")
        // Non-streaming native sendMessage and both WorkBuddy stream branches,
        // plus failure/empty fallback, exercise actual native methods above.
        let cases: [(String, ProbeNetwork.Mode, ProbeNetwork.Mode, ProviderType, Int)] = [
            ("plain sendMessage", .full, .full, .ordinary, 0),
            ("WorkBuddy China EOF", .full, .full, .workBuddyChina, 0),
            ("WorkBuddy AI EOF", .full, .full, .workBuddyAI, 0),
            ("envelope-error fallback", .openError, .full, .ordinary, 1),
            ("empty-EOF fallback", .empty, .full, .ordinary, 1),
            ("reasoning-only agent EOF", .openError, .reasoning, .ordinary, 1)
        ]
        for (label, plain, agent, type, expectedCalls) in cases {
            // Run the actual TestSession measurement, not a fake canonical method.
            ProbeNetwork.reset(plain, agent, type: type)
            let optimizer = ChatOptimizer()
            let before = optimizer.latencyState.cache
            let revision = optimizer.clockValidationRevisions
            var notifications = 0
            let observer = NotificationCenter.default.addObserver(
                forName: ChatOptimizer.latencyUpdatedNotification, object: nil, queue: nil) { _ in
                    notifications += 1
                }
            let start = Date()
            let direct = Task { @MainActor in
                let value = try await TestSession.measureTextLatency(entry: entry, startedAt: start)
                ProbeNetwork.completed = true
                return value
            }
            try await waitFor("first token \(label)") { ProbeNetwork.firstAt != nil }
            precondition(!ProbeNetwork.completed && ProbeNetwork.eofAt == nil,
                         "NATIVE_FIRST_TOKEN_RETURNED_BEFORE_EOF")
            let measured = try await direct.value
            precondition(ProbeNetwork.eofAt != nil && measured.text == (agent == .reasoning
                ? "(the model only produced reasoning output)" : "hello world"),
                "NATIVE_FIRST_TOKEN_RETURNED_BEFORE_EOF")
            precondition(ProbeNetwork.agentCalls == expectedCalls)
            assertClock(measured.elapsed, start: start)
            precondition(optimizer.latencyState.cache.entries == before.entries
                         && optimizer.latencyState.cache.errors == before.errors
                         && optimizer.clockValidationRevisions == revision && notifications == 0,
                         "canonical measurement must not publish/cache/increment validation")
            NotificationCenter.default.removeObserver(observer)

            // Actual batch bridge + measureLatency/race, with no default timer.
            ProbeNetwork.reset(plain, agent, type: type)
            let batchStart = Date()
            let batch = Task { @MainActor in
                let value = await optimizer.measureLatency(entry: entry, sessionId: nil)
                ProbeNetwork.completed = true
                return value
            }
            try await waitFor("batch first token \(label)") { ProbeNetwork.firstAt != nil }
            precondition(!ProbeNetwork.completed, "batch returned TTFT instead of completed reply")
            let result = await batch.value
            precondition(result.error == nil && result.seconds != nil)
            precondition(ProbeNetwork.agentCalls == expectedCalls)
            assertClock(result.seconds!, start: batchStart)
            print("PASS: exact native canonical + batch \(label): waits for full EOF, includes factory/fallback, not first text")
        }

        // Partial output followed by a stream error is never a successful reply.
        // Plain partial failure may legitimately recover using the native agent
        // fallback; failing that fallback must never expose the partial text.
        for type in [ProviderType.ordinary, .workBuddyChina] {
            ProbeNetwork.reset(.partialError, .partialError, type: type)
            let result = await ChatOptimizer().measureLatency(entry: entry, sessionId: nil)
            precondition(result.seconds == nil && result.error != nil)
            precondition(ProbeNetwork.agentCalls == 1)
            ProbeNetwork.reset(.partialError, .full, type: type)
            let start = Date()
            let recovery = try await TestSession.measureTextLatency(entry: entry, startedAt: start)
            precondition(recovery.text == "hello world" && ProbeNetwork.agentCalls == 1)
            assertClock(recovery.elapsed, start: start)
        }
        print("PASS: error before EOF never succeeds from partial text; canonical fallback may recover only after its complete EOF")

        for (plain, agent) in [(ProbeNetwork.Mode.empty, ProbeNetwork.Mode.empty),
                               (.openError, .partialError)] {
            ProbeNetwork.reset(plain, agent)
            do {
                _ = try await TestSession.measureTextLatency(entry: entry)
                preconditionFailure("empty/error canonical reply cannot succeed")
            } catch { precondition(!(error is CancellationError)) }
            ProbeNetwork.reset(plain, agent)
            let result = await ChatOptimizer().measureLatency(entry: entry, sessionId: nil)
            precondition(result.seconds == nil && result.error != nil)
        }
        print("PASS: native empty reply and agent error have no success/latency")

        // Native Quick Test deliberately owns fallback even for plain 429/URL
        // timeout. Batch must mirror it, then expose the final typed failure to
        // the unchanged scheduler cooldown and legacy timeout badge handling.
        for mode in [ProbeNetwork.Mode.rateLimited, .timedOut] {
            ProbeNetwork.reset(mode, mode)
            let failure = await ChatOptimizer().measureLatency(entry: entry, sessionId: nil)
            precondition(failure.seconds == nil && failure.error != nil && failure.retryAllowed)
            precondition(ProbeNetwork.agentCalls == 1)
            precondition(failure.isTimeout == (mode == .timedOut))
            if mode == .rateLimited { precondition(failure.error == "HTTP 429 rate limited") }
            ProbeNetwork.reset(mode, .full)
            let start = Date()
            let recovered = try await TestSession.measureTextLatency(entry: entry, startedAt: start)
            precondition(recovered.text == "hello world" && ProbeNetwork.agentCalls == 1)
            assertClock(recovered.elapsed, start: start)
        }
        print("PASS: native 429/URL-timeout fallback parity and final throttle/legacy-timeout classification")

        for stage in 0..<3 {
            try await cancellationBoundary(stage, batch: false)
            try await cancellationBoundary(stage, batch: true)
        }
        ProbeNetwork.reset()
        let preCancelled = Task { @MainActor in
            do {
                _ = try await TestSession.measureTextLatency(entry: entry)
                preconditionFailure("pre-cancelled native entry cannot succeed")
            } catch { precondition(error is CancellationError) }
        }
        preCancelled.cancel()
        await preCancelled.value
        precondition(ProbeNetwork.factoryAt == nil && ProbeNetwork.providerCalls == 0
                     && ProbeNetwork.agentFactoryCalls == 0 && ProbeNetwork.agentCalls == 0)
        print("PASS: pre-cancelled exact native entry creates no provider/network/fallback")

        ProbeNetwork.reset(.cancelled)
        let cancelled = await ChatOptimizer().measureLatency(entry: entry, sessionId: nil)
        precondition(cancelled.seconds == nil && cancelled.error == "cancelled"
                     && ProbeNetwork.agentCalls == 0)
        ProbeNetwork.reset()
        let optimizer = ChatOptimizer()
        let task = Task { @MainActor in
            await optimizer.measureLatency(entry: entry, sessionId: nil)
        }
        try await waitFor("cancel after first text") { ProbeNetwork.firstAt != nil }
        task.cancel()
        let cancellation = await task.value
        precondition(cancellation.seconds == nil && cancellation.error == "cancelled")
        try await waitFor("cancelled provider releases permit") { optimizer.activeCount == 0 }
        print("PASS: canonical cancellation and caller cancellation do not publish partial success or leak permits")

        ProbeNetwork.reset()
        let deadlineOptimizer = ChatOptimizer()
        let timedOut = await deadlineOptimizer.measureLatency(entry: entry, sessionId: nil, timeout: 0.14)
        precondition(timedOut.seconds == nil && timedOut.isTimeout)
        try await waitFor("explicit timeout releases permit") { deadlineOptimizer.activeCount == 0 }
        print("PASS: explicit deadline still wins over bounded provider and retains legacy timeout classification")
        print("PASS: native completed-response clock regressions (no real models/network)")
    }
}
'''


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--static-only', action='store_true')
    parser.add_argument('--require-swift', action='store_true',
                        help='fail closed unless Swift runtime tests execute')
    parser.add_argument('--emit-dir', type=Path,
                        help='forward persistent evidence directory to the scheduler harness')
    args = parser.parse_args()
    if args.static_only and args.require_swift:
        parser.error('--static-only and --require-swift are mutually exclusive')
    root = Path(__file__).resolve().parents[1]
    # The parent supplies exact production scheduler/cache/race declarations.
    # Delegate static generation too, so both CLI entry points emit the SAME
    # manifest schema and never label static validation as a runtime pass.
    command = [sys.executable, str(root / 'scripts/test_speedtest_regression.py')]
    if args.static_only:
        command.append('--static-only')
    if args.require_swift:
        command.append('--require-swift')
    if args.emit_dir:
        command += ['--emit-dir', str(args.emit_dir)]
    raise SystemExit(subprocess.run(command, timeout=900).returncode)
