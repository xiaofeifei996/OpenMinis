#!/usr/bin/env python3
"""Offline lifecycle guards; optional Swift executes the REAL execute() excerpt.

No kernel, app storage, network, credentials, or Xcode required. Run with
--require-swift on a Swift-equipped CI worker to forbid a runtime skip.
--source-ref REV checks a historical tree without checking it out (negative control).
Source guards are not a Swift build or proof of on-device scheduling behavior.
"""
from pathlib import Path
import argparse
import json
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PARSER = argparse.ArgumentParser(description=__doc__)
PARSER.add_argument('--require-swift', action='store_true')
PARSER.add_argument('--source-ref', help='read Swift sources from this local git revision')
ARGS = PARSER.parse_args()


def source(relative):
    path = 'src/ios/' + relative
    if ARGS.source_ref:
        return subprocess.check_output(
            ['git', 'show', f'{ARGS.source_ref}:{path}'], cwd=ROOT,
            text=True, timeout=30)
    return (ROOT / path).read_text()


def between(text, start, end):
    return text[text.index(start):text.index(end, text.index(start))]


COORD = source('Agent/ISH/ISHExecutionCoordinator.swift')
SSE = source('Agent/Chat/AIChatViewModel+SSEStream.swift')
LOOP = source('Agent/Chat/AIChatViewModel+AgentLoop.swift')
TOOLS = source('Agent/Chat/AIChatViewModel+ConcurrentTools.swift')
MODELS = source('Agent/Chat/ChatModels.swift')
EXECUTE = between(COORD, '    func execute(', '    /// Called from loadSession()')
COMPLETE = between(SSE, 'case .toolCallComplete(let rawId,', 'case .thinkingDelta(')
SINGLE = TOOLS[TOOLS.index('    func executeSingleToolUse('):]
STATUS = between(MODELS, 'enum ToolBlockStatus:', '/// A single block')


class SourceGuards(unittest.TestCase):
    # Do not dump entire app source files when a source contract is absent.
    def assertIn(self, member, container, msg=None):
        self.assertTrue(member in container, msg or f'missing source contract: {member!r}')

    def assertNotIn(self, member, container, msg=None):
        self.assertFalse(member in container, msg or f'unexpected source contract: {member!r}')

    def test_cleanup_installed_before_cancellation_mount_or_await(self):
        append = EXECUTE.index('perSessionInflight[sessionId, default: []].append(head)')
        cleanup = EXECUTE.index('defer {', append)
        check = EXECUTE.index('try Task.checkCancellation()')
        mount = EXECUTE.index('ensureStaticMountsInitialized(for: sessionId)')
        run = EXECUTE.index('return try await runCommand(')
        self.assertLess(append, cleanup)
        self.assertLess(cleanup, check)
        self.assertLess(check, mount)
        self.assertLess(mount, run)
        self.assertNotRegex(EXECUTE[append:cleanup], r'\b(try|await)\b')

    def test_cleanup_removes_only_own_entry_and_syncs_empty_snapshot(self):
        cleanup = between(EXECUTE, 'defer {', 'try Task.checkCancellation()')
        for expected in ['firstIndex(where: { $0.id == myId })', 'queue.remove(at: idx)',
                         'perSessionInflight[sessionId] = queue.isEmpty ? nil : queue',
                         'syncInflightPidSnapshot()']:
            self.assertIn(expected, cleanup)
        self.assertNotIn('removeAll(', cleanup)

    def test_status_enum_stays_compatible(self):
        self.assertEqual(re.findall(r'^    case (\w+)', STATUS, re.M),
                         ['streaming', 'running', 'success', 'failed', 'cancelled'])
        self.assertIn('@Published var toolDispatchPending = false', MODELS)
        self.assertIn('toolDispatchPending && toolStatus == .running', MODELS)

    def test_complete_means_queued_not_execution_start(self):
        self.assertIn('toolDispatchPending = true', COMPLETE)
        self.assertIn('toolStartTime = nil', COMPLETE)
        self.assertNotIn('toolStartTime = Date()', COMPLETE)
        self.assertIn('ToolExecutionTrace.record(.queued, toolID: messages[msgIdx].blocks[blockIdx].id)', COMPLETE)
        self.assertNotIn('speakQueued(Self.makeToolSpeech', COMPLETE)
        self.assertIn('AppLocalized("Waiting to dispatch")', COMPLETE)

    def test_dispatch_follows_prechecks_not_batch_scheduling(self):
        preflight = SINGLE.index('if let preflightError = Self.preflightValidateToolCall')
        dispatch = SINGLE.index('ToolExecutionTrace.record(.dispatched)')
        handler = SINGLE.index('switch tu.name {')
        self.assertLess(preflight, dispatch)
        self.assertLess(dispatch, handler)
        self.assertIn('block.toolDispatchPending = false', SINGLE[preflight:dispatch])
        self.assertIn('block.toolStartTime = Date()', SINGLE[preflight:dispatch])
        self.assertNotIn('[ToolLifecycle] DISPATCHED', LOOP)
        self.assertIn('defer { ToolExecutionTrace.record(.terminal) }', SINGLE[:preflight])
        self.assertLess(SINGLE.index('defer { ToolExecutionTrace.record(.terminal) }'),
                        SINGLE.index('if Task.isCancelled || self.userDidCancel'))

    def test_batch_waits_preserved_and_local_uuid_reaches_handler(self):
        for existing in ['while added - harvested >= Self.maxConcurrentTools',
                         'BatchToolOrder.writersBefore(', 'outcomesByIndex[pair.0] = pair.1']:
            self.assertIn(existing, LOOP)
        self.assertIn('messages[msgIdx].blocks[tu.blockIdx].id : UUID()', LOOP)
        scoped = between(LOOP, 'ToolExecutionTrace.$toolID.withValue(toolTraceID)', 'return (idx, outcome)')
        self.assertIn('await self.executeSingleToolUse(', scoped)

    def test_sparse_trace_has_only_typed_non_payload_fields(self):
        trace = between(COORD, 'enum ToolExecutionTrace {', '/// Result of a coordinated')
        self.assertIn('@TaskLocal static var toolID: UUID?', trace)
        self.assertIn('case queued, dispatched, spawn, pid, exit, timeout, terminal', trace)
        self.assertNotRegex(trace, r'command|toolArgs|\.content|\.output|token')
        line = next(line for line in trace.splitlines() if 'logger.info(' in line)
        self.assertEqual(set(re.findall(r'\\\(([^)]+)\)', line)),
                         {'tool', 'execution', 'phase.rawValue', 'pidText', 'exitText', 'errorText', 'uptimeMs'})
        delta = between(SSE, 'case .toolInputDelta(let name, let accumulated):',
                        'case .toolCallComplete(let rawId,')
        self.assertNotIn('ToolExecutionTrace.record(', delta)
        output_callback = between(COORD, 'lineCallback: { line, _ in', '}, completion:')
        self.assertNotIn('ToolExecutionTrace', output_callback)

    def test_spawn_pid_exit_timeout_are_at_observed_boundaries(self):
        run = between(COORD, '    private func runCommand(', '    private func recordInflightPid(')
        spawn = run.index('ToolExecutionTrace.record(.spawn')
        native = run.index('let pid = ISHShellExecutor.executeExecutable(')
        pid = run.index('ToolExecutionTrace.record(.pid')
        timeout = run.index('let work = DispatchWorkItem')
        self.assertLess(spawn, native)
        self.assertLess(native, pid)
        # 1.16 guards a wedged spawn separately from the command runtime.
        self.assertLess(timeout, run.index('execute: spawnGuard'))
        self.assertLess(run.index('execute: spawnGuard'), run.index('Self.spawnQueue.async'))
        self.assertLess(run.index('Self.spawnQueue.async'), spawn)
        self.assertLess(pid, run.index('switch handoff.spawnReturned(pid)'))
        self.assertLess(run.index('switch handoff.spawnReturned(pid)'), run.index('deadline: .now() + effectiveTimeout'))
        self.assertIn('myId, pid: handoff.currentPid)', run)
        self.assertIn('let traceToolID = ToolExecutionTrace.toolID', run)
        for phase in ['spawn', 'pid', 'exit', 'timeout']:
            self.assertIn(f'record(.{phase}, toolID: traceToolID, executionID: myId', run)
        timed = run[timeout:]
        self.assertLess(timed.index('guard claimResume()'), timed.index('record(.timeout'))
        self.assertIn('let effectiveTimeout = timeout ?? 300', run)
        self.assertIn('deadline: .now() + effectiveTimeout', run)
        self.assertIn('let resumeLock = NSLock()', run)
        self.assertIn('if resumed { return false }', run)

    def test_existing_stop_timeout_continuation_safety_retained(self):
        run = between(COORD, '    private func runCommand(', '    private func recordInflightPid(')
        timed = run[run.index('// Timeout safety net'):]
        resume = timed.index('continuation.resume(returning: ISHCommandResult(output: timedOutput, exitCode: -1))')
        kill = timed.index('ISHShellExecutor.killProcessGroup(pid)')
        self.assertLess(resume, kill)
        self.assertIn('DispatchQueue.global(qos: .utility).asyncAfter(', timed)
        self.assertNotIn('Self.killQueue.asyncAfter', COORD)
        self.assertIn('Self.killQueue.async { ISHShellExecutor.finalizeTimedOutPid(pid) }', run)
        # Abandon, timeout, executor callback, and 1.16's spawn-failure branch.
        self.assertEqual(COORD.count('Self.unregisterAbandon(myId)'), 4)
        self.assertIn('static let stopAbandonGrace: TimeInterval = 3', COORD)
        self.assertIn('(ownerId == nil || (e.ownerId ?? e.sessionId) == ownerId)', COORD)
        self.assertIn('executorError: Int(result.error.rawValue)', run)

    def test_waiting_is_visible_and_localized_without_new_persistence(self):
        for path in ['Views/Chat/AssistantBlockView.swift', 'Views/Chat/ToolLiveSheet.swift']:
            view = source(path)
            self.assertIn('block.isAwaitingToolDispatch', view)
            self.assertIn('AppLocalized("Waiting to dispatch")', view)
        strings = json.loads(source('Localizable.xcstrings'))['strings']['Waiting to dispatch']['localizations']
        self.assertEqual(strings['zh-Hans']['stringUnit']['value'], '等待派发')
        self.assertEqual(strings['zh-Hant']['stringUnit']['value'], '等待派發')
        self.assertEqual(strings['en']['stringUnit']['value'], 'Waiting to dispatch')

def run_swift_runtime():
    template = (ROOT / 'scripts/tool-execution-state-tests/main.swift.in').read_text()
    predicate = re.search(r'    var isAwaitingToolDispatch: Bool \{[^}]+\}', MODELS).group(0)
    fragments = {
        'TRACE': between(COORD, 'enum ToolExecutionTrace {', '/// Result of a coordinated'),
        'RESULT': between(COORD, 'struct ISHCommandResult {', '/// Errors specific'),
        'ERROR': between(COORD, 'enum ISHCoordinatorError:', '/// Global coordinator'),
        'STATUS': STATUS,
        'PENDING_PREDICATE': predicate,
        'INFLIGHT': between(COORD, '    private struct InflightExec {', '    /// Set of sessions'),
        'SNAPSHOT': between(COORD, '    private static let inflightPidLock', '    // MARK: - [T-shell-stop-abandon] Abandon handles'),
        'EXECUTE': EXECUTE,
    }
    for name, fragment in fragments.items():
        marker = f'/* PRODUCTION_{name} */'
        if template.count(marker) != 1:
            raise AssertionError(f'expected exactly one template marker: {name}')
        template = template.replace(marker, fragment)
    if '/* PRODUCTION_' in template:
        raise AssertionError('unresolved runtime fixture marker')
    print('PASS: isolated Swift fixture assembled from production snippets', flush=True)
    swiftc = shutil.which('swiftc')
    if not swiftc:
        print('SKIP: Swift runtime fixtures (swiftc not installed); source guards are NOT a Swift build.', flush=True)
        return 1 if ARGS.require_swift else 0
    with tempfile.TemporaryDirectory(prefix='minis-execution-state-') as directory:
        swift = Path(directory) / 'main.swift'
        binary = Path(directory) / 'lifecycle-tests'
        swift.write_text(template)
        subprocess.run([swiftc, '-swift-version', '5', '-parse-as-library', str(swift), '-o', str(binary)],
                       check=True, timeout=120)
        subprocess.run([str(binary)], check=True, timeout=60)
    return 0


def main():
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(SourceGuards)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    if not result.wasSuccessful():
        return 1
    return run_swift_runtime()


if __name__ == '__main__':
    raise SystemExit(main())
