#!/usr/bin/env python3
"""Manual-only native latency guard. No network, no Python model of Swift rules.

Import check_source(sources) for non-exiting static checks; call main(argv) to
persist Evidence and compile/run verbatim production fragments on macOS CI.
Linux must use --static-only; --require-swift fails closed without swiftc.
"""
import argparse
import json
from pathlib import Path
import re
import sys
import tempfile
import traceback

from speedtest_probe_clock import Evidence, OPTIMIZER_PATH, declaration

ROOT = Path(__file__).resolve().parents[1]
APP = 'src/ios/MinisApp.swift'
PICKER = 'src/ios/Views/Providers/UnifiedModelPicker.swift'
SETTINGS = 'src/ios/Views/Settings/SettingsSheet.swift'
STRINGS = 'src/ios/Localizable.xcstrings'
SELF = 'scripts/test_manual_latency_only.py'
SOURCES = (OPTIMIZER_PATH, APP, PICKER, SETTINGS, STRINGS)
TITLE = 'Pick the fastest tested model'
FOOTER = ('The rewrite button beside the composer turns your text into a clearer prompt. '
          'Speed tests run only when started manually and measure the same complete '
          'text response as Quick Test; queue waiting time is not included.')
MARKER = 'MANUAL_ONLY_UNEXPECTED_PROBE'
GLOBAL_ACTION = '                SpeedTestButton(export: exportSpeedTestDiagnostics)'
INSTANCE_ACTION = '                        InstanceSpeedTestButton(instanceId: item.instance.id'
# Ban actual executable identifiers/calls, not comments or explanatory UI text.
PROBE = re.compile(r'\b(?:speedTest\w*|ensureLatency\w*|measureLatency|'
                   r'performLatencyProbe|measureTextLatency|performTestStatic|'
                   r'sendMessage|streamMessage|streamAgentMessageClamped|'
                   r'performTextProbe|performAgentTextProbe)\b\s*\(|\bURLSession\b')


def code_only(text):
    """Mask comments/literals without changing offsets (enough for these sources).

    This is a source guard, not a Swift parser. Native compilation below is the
    authority for the extracted rule semantics. Executable interpolation should
    not contain latency calls either; whole-token removal checks also cover the
    deleted ensureLatency/beforeSpeedTest hooks, including inside literals.
    """
    return re.sub(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|#"[\s\S]*?"#|"(?:\\.|[^"\\])*"',
                  lambda m: ''.join('\n' if char == '\n' else ' ' for char in m.group()), text)


def fragments(source):
    return {name: declaration(source, marker) for name, marker in [
        ('cache', 'struct ModelLatencyCache:'),
        ('availableEntries', '    func availableEntries()'),
        ('fastestEntry', '    func fastestEntry()'),
        ('applyAutoRules', '    func applyAutoRules(')]}


def reachable_rules(source):
    """Follow local method/property references so a helper cannot hide a probe."""
    source = source[source.index('final class ChatOptimizer {'):]
    masked = code_only(source)
    definitions = {}
    pattern = r'(?m)^[ \t]*(?:(?:private|fileprivate|public|static|nonisolated|override)[ \t]+)*(?:func|var)[ \t]+(\w+)[^\n]*'
    for match in re.finditer(pattern, masked):
        # Stored properties have no same-line body; do not swallow the next decl.
        if '{' not in match.group() and '(' not in match.group():
            continue
        try:
            body = declaration(source, source[match.start():match.end()])
        except (ValueError, AssertionError):
            continue
        definitions.setdefault(match.group(1), []).append(body)
    pending, seen, bodies = ['applyAutoRules', 'fastestEntry'], set(), []
    while pending:
        name = pending.pop()
        if name in seen:
            continue
        seen.add(name)
        for body in definitions.get(name, []):
            bodies.append(body)
            identifiers = set(re.findall(r'\b\w+\b', code_only(body)))
            pending.extend(identifiers.intersection(definitions).difference(seen))
    return '\n'.join(bodies)


def check_source(sources):
    """Return named booleans; never exit/assert, including for mutated sources."""
    checks = {}
    try:
        source, app, picker = (sources[p] for p in (OPTIMIZER_PATH, APP, PICKER))
        parts = fragments(source)
        checks['production rule/cache/availability declarations extract'] = True
        checks['deleted once-only entry point and injectable hooks stay removed'] = (
            not re.search(r'\b(?:ensureLatency\w*|beforeSpeedTest)\b', source + app + picker)
            and not re.search(r'\bspeedTest\s*:', parts['applyAutoRules']))
        checks['launch and foreground contain no latency request entry points'] = not PROBE.search(code_only(app))
        manual = [declaration(picker, marker) for marker in (GLOBAL_ACTION, INSTANCE_ACTION)]
        outside = picker
        for action in manual:
            outside = outside.replace(action, ' ' * len(action), 1)
        checks['picker probes occur only inside the two explicit manual actions'] = not PROBE.search(code_only(outside))
        checks['global manual action retains all-account testing'] = (
            'await ChatOptimizer.shared.speedTestAll(' in manual[0] and 'includeAllAccounts: true' in manual[0])
        checks['instance manual action retains scoped testing'] = 'await ChatOptimizer.shared.speedTestInstance(' in manual[1]
        reachable = reachable_rules(source)
        checks['auto rules and transitively referenced local helpers never probe'] = (
            'func applyAutoRules(' in reachable and 'func fastestEntry()' in reachable
            and not PROBE.search(code_only(reachable)))
        auto, fastest = parts['applyAutoRules'], parts['fastestEntry']
        checks['auto rules use cache-only fastest selection and preserve manual pin'] = all(
            token in auto for token in ['guard !sessionId.isEmpty else { return false }',
                'autoPickFastestEnabled', '!isManuallyPinned(for: sessionId)', 'let fastest = fastestEntry()'])
        checks['fastest candidates require available measured finite positive cache'] = all(
            token in fastest for token in ['availableEntries().filter', 'guard let seconds = cache.entries[entry.id]',
                'seconds.isFinite && seconds > 0', 'return entries.min('])
        checks['rule/selection paths do not write latency cache'] = not re.search(
            r'\b(?:writeLatencyCache|recordSuccessfulTextQuickTest|recordFailedTextQuickTest|replaceCache)\b',
            code_only(reachable))
        readonly = '\n'.join(declaration(source, marker) for marker in (
            '    private init()', '    private func readLatencyCache()', '    var latencyCache:'))
        checks['initialization and cache readers never probe'] = not PROBE.search(code_only(readonly))
        checks['initialization and cache readers preserve persisted measurements and errors'] = not re.search(
            r'\b(?:writeLatencyCache|recordSuccessfulTextQuickTest|recordFailedTextQuickTest|replaceCache|'
            r'removeValue|removeAll|post)\s*\(|\b(?:entries|errors|unavailable)\s*\[.*?\]\s*=',
            code_only(readonly))
        scheduler = declaration(source, '    func speedTestAll(')
        checks['manual testing does not change session binding or invoke auto rules'] = not re.search(
            r'\b(?:bindSession|setBinding|applyAutoRules)\b', code_only(scheduler))
        settings = sources[SETTINGS]
        checks['settings use the two manual-only localization keys'] = all('"' + key + '"' in settings for key in (TITLE, FOOTER))
        catalog = json.loads(sources[STRINGS])['strings']
        checks['manual-only keys include English and both Chinese localizations'] = all(
            catalog.get(key, {}).get('localizations', {}).get(locale, {}).get('stringUnit', {}).get('value')
            for key in (TITLE, FOOTER) for locale in ('en', 'zh-Hans', 'zh-Hant'))
    except (KeyError, ValueError, AssertionError, TypeError) as exc:
        checks['source guard extraction/shape: ' + str(exc)] = False
    return checks


def inject(source, marker, statement):
    original = declaration(source, marker)
    opening = original.index('{') + 1
    changed = original[:opening] + '\n' + statement + original[opening:]
    return source.replace(original, changed, 1)


def controlled_mutations(sources):
    """Re-run the entire static guard on real, controlled source edits."""
    cases = [
        ('launch', APP, '                .onAppear {', 'Task { await ChatOptimizer.shared.speedTestAll(sessionId: nil) }',
         'launch and foreground contain no latency request entry points'),
        ('foreground', APP, '    private func handleScenePhaseChange(', 'Task { await ChatOptimizer.shared.ensureLatencyDataOnce() }',
         'launch and foreground contain no latency request entry points'),
        ('picker-appear', PICKER, '        .onAppear {', 'Task { await ChatOptimizer.shared.speedTestAll(sessionId: nil) }',
         'picker probes occur only inside the two explicit manual actions'),
        ('auto-rules', OPTIMIZER_PATH, '    func applyAutoRules(', 'Task { await self.speedTestAll(sessionId: sessionId) }',
         'auto rules and transitively referenced local helpers never probe'),
        ('auto-helper', OPTIMIZER_PATH, '    private func readLatencyCache()', 'Task { await self.measureLatency() }',
         'auto rules and transitively referenced local helpers never probe'),
        ('init-probe', OPTIMIZER_PATH, '    private init()',
         'Task { await self.speedTestAll(sessionId: nil) }',
         'initialization and cache readers never probe'),
        ('getter-cleanup', OPTIMIZER_PATH, '    var latencyCache:',
         'NotificationCenter.default.post(name: Self.latencyUpdatedNotification, object: nil)',
         'initialization and cache readers preserve persisted measurements and errors'),
    ]
    results, texts = {}, {}
    for name, path, marker, statement, target in cases:
        changed = dict(sources)
        changed[path] = inject(sources[path], marker, statement)
        checks = check_source(changed)
        results[name] = {'target_check': target, 'rejected': checks.get(target) is False,
                         'failed_checks': [key for key, value in checks.items() if not value]}
        texts[name] = (path, changed[path])
    return results, texts


SWIFT_STUBS = r'''
import Foundation
struct ModelEntry: Equatable, Sendable {
    let id: String
    var providerInstanceId: String = "enabled"
    var isHidden: Bool = false
    var isUnavailableFromProvider: Bool = false
}
struct Instance { let id: String; var isEnabled = true; var hasAnyCredential = true }
struct Catalog {
    var instances = [Instance(id: "enabled"), Instance(id: "disabled", isEnabled: false),
                     Instance(id: "no-key", hasAnyCredential: false)]
    var entries: [ModelEntry] = []
    func visibleEntries(for id: String) -> [ModelEntry] {
        entries.filter { $0.providerInstanceId == id && !$0.isHidden }
    }
}
struct Log { func info(_ message: String) {} }
@MainActor final class ProbeCounter {
    var calls = 0
    var waiter: CheckedContinuation<Void, Never>?
    func hit() { calls += 1; waiter?.resume(); waiter = nil }
    func waitForInvocation() async {
        if calls > 0 { return }
        await withCheckedContinuation { waiter = $0 }
    }
}
@MainActor final class ChatOptimizer {
    var store = Catalog()
    var cache = ModelLatencyCache()
    var active: ModelEntry?
    var pinned = false
    var autoPickFastestEnabled = true
    var autoSwitchUnavailableEnabled = true
    var replacement: ModelEntry?
    var bindings: [String] = []
    let logger = Log()
    let probes = ProbeCounter()
    private func readLatencyCache() -> ModelLatencyCache { cache }
    private func currentEntry(for sessionId: String) -> ModelEntry? { active }
    private func isManuallyPinned(for sessionId: String) -> Bool { pinned }
    private func replacementIfUnavailable(_ entry: ModelEntry?) -> ModelEntry? { replacement }
    private func bindSession(_ sessionId: String, to entry: ModelEntry) {
        bindings.append(sessionId + ":" + entry.id); active = entry
    }
    // Compilation-sensitive traps: deleted/request APIs remain resolvable in a
    // regression, so adding an accidental call must not be killed by compile error.
    func speedTestAll(sessionId: String?) async { probes.hit() }
    func measureLatency() async { probes.hit() }
    func measureLatency(entry: ModelEntry, sessionId: String?) async { probes.hit() }
    func ensureLatencyDataOnce() async { probes.hit() }
    func ensureLatencyDataOnce(sessionId: String?) async { probes.hit() }
'''

SWIFT_TESTS = r'''
}
@main struct ManualLatencyTests {
    @MainActor static func settle(_ optimizer: ChatOptimizer, session: String) async {
        // Real scheduling, not an immediate assertion after creating a Task.
        // A FIFO main-actor hop plus repeated yields drains this bounded fixture.
        await Task { @MainActor in await Task.yield() }.value
        for _ in 0..<64 { await Task.yield() }
        if CommandLine.arguments.contains("--expect-probe-task"),
           !session.isEmpty, optimizer.cache.entries.isEmpty {
            // Mutant MUST actually enter fake speedTestAll before the assertion.
            // External process timeout is NOT accepted as a killed mutant.
            await optimizer.probes.waitForInvocation()
        }
        precondition(optimizer.probes.calls == 0, "MANUAL_ONLY_UNEXPECTED_PROBE")
    }
    @MainActor static func checked(_ optimizer: ChatOptimizer, session: String = "session") async -> Bool {
        let snapshot = optimizer.cache.entries.mapValues { $0.bitPattern }
        let errors = optimizer.cache.errors
        let unavailable = optimizer.cache.unavailable
        let changed = await optimizer.applyAutoRules(sessionId: session)
        await settle(optimizer, session: session)
        precondition(snapshot == optimizer.cache.entries.mapValues { $0.bitPattern }, "CACHE_WAS_REWRITTEN")
        precondition(errors == optimizer.cache.errors && unavailable == optimizer.cache.unavailable, "CACHE_METADATA_WAS_REWRITTEN")
        return changed
    }
    @MainActor static func main() async {
        let slow = ModelEntry(id: "slow")
        let fast = ModelEntry(id: "fast")
        let untested = ModelEntry(id: "untested")
        let emptySession = ChatOptimizer()
        emptySession.store.entries = [slow, fast]
        emptySession.cache.entries = ["slow": 5, "fast": 1]
        let emptyChanged = await checked(emptySession, session: "")
        precondition(!emptyChanged && emptySession.bindings.isEmpty, "EMPTY_SESSION_CHANGED")
        print("PASS: empty session is inert even with a measured fastest model")

        for enabled in [true, false] {
            let empty = ChatOptimizer()
            empty.autoPickFastestEnabled = enabled
            empty.store.entries = [slow, fast]
            empty.active = slow
            let changed = await checked(empty)
            precondition(!changed && empty.bindings.isEmpty && empty.active == slow, "EMPTY_CACHE_BOUND")
            precondition(empty.fastestEntry() == nil, "EMPTY_CACHE_SELECTED_UNTESTED")
            print("PASS: empty cache, auto-pick \(enabled), no request or binding")
        }

        let measured = ChatOptimizer()
        measured.store.entries = [untested, slow, fast,
            ModelEntry(id: "disabled", providerInstanceId: "disabled"),
            ModelEntry(id: "no-key", providerInstanceId: "no-key"),
            ModelEntry(id: "hidden", isHidden: true),
            ModelEntry(id: "delisted", isUnavailableFromProvider: true)]
        measured.active = slow
        measured.cache.entries = ["slow": 9, "fast": 2, "disabled": 0.1,
                                  "no-key": 0.1, "hidden": 0.1, "delisted": 0.1]
        let selected = await checked(measured)
        precondition(selected && measured.active == fast && measured.bindings == ["session:fast"], "FASTEST_AVAILABLE_NOT_SELECTED")
        print("PASS: fastest cached eligible model selected; disabled, credentialless, hidden, delisted excluded")
        let unchanged = await checked(measured)
        precondition(!unchanged && measured.bindings.count == 1, "FASTEST_REBOUND")
        print("PASS: already selected measured fastest is not rebound")

        let disabled = ChatOptimizer()
        disabled.autoPickFastestEnabled = false
        disabled.store.entries = [slow, fast]
        disabled.cache.entries = ["slow": 9, "fast": 2]
        disabled.active = slow
        let disabledChanged = await checked(disabled)
        precondition(!disabledChanged && disabled.bindings.isEmpty && disabled.active == slow, "DISABLED_AUTOPICK_BOUND")
        print("PASS: auto-pick off leaves an existing measured cache and binding unchanged")

        let pinned = ChatOptimizer()
        pinned.store.entries = [slow, fast]
        pinned.cache.entries = ["slow": 9, "fast": 2]
        pinned.cache.errors = ["old": "historical"]
        pinned.active = slow
        pinned.pinned = true
        let pinChanged = await checked(pinned)
        precondition(!pinChanged && pinned.active == slow && pinned.bindings.isEmpty, "MANUAL_PIN_OVERRIDDEN")
        print("PASS: manual model with existing cache is neither overridden nor rewritten")

        let historical = ChatOptimizer()
        historical.store.entries = [untested]
        historical.cache.entries = ["removed-model": 0.1]
        historical.active = untested
        let historyChanged = await checked(historical)
        precondition(!historyChanged && historical.fastestEntry() == nil && historical.bindings.isEmpty, "HISTORY_SELECTED_UNTESTED")
        print("PASS: cache containing only a deleted model never promotes an untested model")

        for invalid in [Double.nan, Double.infinity, -Double.infinity, 0, -1] {
            let optimizer = ChatOptimizer()
            optimizer.store.entries = [slow, untested]
            optimizer.cache.entries = ["slow": invalid]
            let changed = await checked(optimizer)
            precondition(!changed && optimizer.fastestEntry() == nil && optimizer.bindings.isEmpty, "INVALID_CACHE_SELECTED")
            print("PASS: invalid/nonpositive cached value \(invalid) cannot select a model")
        }
        let mixed = ChatOptimizer()
        mixed.store.entries = [slow, fast, untested]
        mixed.cache.entries = ["slow": .nan, "fast": 2]
        let mixedChanged = await checked(mixed)
        precondition(mixedChanged && mixed.active == fast, "INVALID_CACHE_MASKED_VALID")
        print("PASS: invalid cache does not mask a valid tested candidate")

        let switched = ChatOptimizer()
        switched.autoPickFastestEnabled = false
        switched.store.entries = [slow, fast]
        switched.cache.entries = ["fast": 2]
        switched.active = slow
        switched.replacement = fast
        let switchChanged = await checked(switched)
        precondition(switchChanged && switched.active == fast, "UNAVAILABLE_SWITCH_BROKEN")
        print("PASS: unavailable replacement remains independent of speed testing")
        print("PASS: all manual-only native latency runtime regressions")
    }
}
'''


def build_program(parts):
    # Preserve entire declarations, including access modifiers and function body.
    return ('import Foundation\n' + parts['cache'] + '\n' + SWIFT_STUBS
            + '\n' + '\n'.join(parts[name] for name in ('availableEntries', 'fastestEntry', 'applyAutoRules'))
            + '\n' + SWIFT_TESTS)


def runtime_mutant(program, parts):
    original = parts['applyAutoRules']
    guard = '        guard !sessionId.isEmpty else { return false }'
    if original.count(guard) != 1 or program.count(original) != 1:
        raise ValueError('runtime mutation anchor no longer unique')
    changed = original.replace(guard, guard + '\n' +
        '        if readLatencyCache().entries.isEmpty {\n'
        '            Task { await self.speedTestAll(sessionId: sessionId) }\n'
        '        }', 1)
    return program.replace(original, changed, 1)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--static-only', action='store_true')
    parser.add_argument('--require-swift', action='store_true')
    parser.add_argument('--emit-dir', type=Path)
    args = parser.parse_args(argv)
    if args.static_only and args.require_swift:
        parser.error('--static-only and --require-swift are mutually exclusive')
    temporary = None if args.emit_dir else tempfile.TemporaryDirectory(prefix='manual-latency-')
    evidence = Evidence(args.emit_dir or temporary.name, ROOT, args)
    evidence.data['scope'] = ('Exact production applyAutoRules/fastestEntry/availableEntries plus fake catalog, '
                              'cache, binding and probe counters. No network. Not iOS UI/device validation.')
    try:
        for path in SOURCES + (SELF, 'scripts/speedtest_probe_clock.py'):
            evidence.source(path)
        sources = {path: (ROOT / path).read_text() for path in SOURCES}
        checks = check_source(sources)
        evidence.data['checks'] = checks
        negative, mutated = controlled_mutations(sources)
        evidence.data['static_mutations'] = negative
        for name, result in negative.items():
            checks['controlled source mutation rejected: ' + name] = result['rejected']
        evidence.data['static_check_count'] = len(checks)
        for name, passed in checks.items():
            print(('PASS: ' if passed else 'FAIL: ') + name, flush=True)
        # Exact changed files make static rejection reproducible, not needle-only
        # self-certification. Never write mutations to the repository sources.
        for name, (path, text) in mutated.items():
            evidence.artifact('StaticMutant-' + name + '.swift', text)
        parts = fragments(sources[OPTIMIZER_PATH])
        program = build_program(parts)
        swift = evidence.artifact('ManualLatencyOnly.swift', program)
        mutant = evidence.artifact('Mutant-ManualLatencyOnly.swift', runtime_mutant(program, parts))
        for name, fragment in parts.items():
            if fragment not in program:
                raise AssertionError('non-verbatim extraction: ' + name)
            evidence.fragment(name, OPTIMIZER_PATH, sources[OPTIMIZER_PATH], fragment,
                              ['ManualLatencyOnly.swift'] + ([] if name == 'applyAutoRules' else ['Mutant-ManualLatencyOnly.swift']))
        mutation = {'source_contract_checked': False, 'compile_success': False,
                    'runtime_executed': False, 'runtime_returncode': None,
                    'runtime_killed': False, 'expected_marker': MARKER,
                    'expected_marker_found': False, 'unique_precondition_marker': False,
                    'scope': 'One empty-cache Task injection; requires compile=0, real nonzero exit and exact precondition marker'}
        # Explicitly prove the runtime mutation also violates the static contract.
        mutant_sources = dict(sources)
        original = parts['applyAutoRules']
        mutated_rule = declaration(mutant.read_text(), '    func applyAutoRules(')
        mutant_sources[OPTIMIZER_PATH] = sources[OPTIMIZER_PATH].replace(original, mutated_rule, 1)
        mutation['source_contract_checked'] = check_source(mutant_sources).get(
            'auto rules and transitively referenced local helpers never probe') is False
        evidence.data['mutations']['empty-cache-task'] = mutation
        evidence.data['static_contracts_passed'] = all(checks.values()) and mutation['source_contract_checked']
        evidence.flush()
        if not evidence.data['static_contracts_passed']:
            raise RuntimeError('manual-only static contracts failed')
        if args.static_only:
            evidence.data['success'] = True
            evidence.flush()
            print(f'PASS: {len(checks)} static checks; runtime_executed=false, runtime_success=false')
            print('SKIP: Swift compile/run and runtime mutant; no native runtime claim')
            return 0
        if not evidence.data['swiftc']:
            raise RuntimeError('swiftc unavailable: Swift runtime NOT executed; use --static-only on Linux')
        compiler = evidence.data['swiftc']
        binary = evidence.directory / 'manual-latency-only'
        evidence.require('manual-only.compile', [compiler, '-swift-version', '5', '-parse-as-library',
                                               str(swift), '-o', str(binary)], 90)
        evidence.require('manual-only.run', [str(binary)], 90,
                         'PASS: all manual-only native latency runtime regressions')
        mutant_binary = evidence.directory / 'mutant-manual-latency-only'
        compile_result = evidence.command('mutant-empty-cache.compile',
            [compiler, '-swift-version', '5', '-parse-as-library', str(mutant), '-o', str(mutant_binary)], 90)
        mutation['compile_success'] = compile_result['success']
        evidence.flush()
        if not compile_result['success']:
            raise RuntimeError('runtime mutant must compile; compilation failure is NOT a kill')
        run = evidence.command('mutant-empty-cache.run', [str(mutant_binary), '--expect-probe-task'], 30)
        stdout = Path(run['stdout']).read_text(errors='replace')
        stderr = Path(run['stderr']).read_text(errors='replace')
        # Ignore crash backtraces; only actual Swift precondition diagnostic lines
        # count. Another precondition failure, signal, hang or compile error is not
        # the requested mutation kill. A watchdog timeout never counts as nonzero.
        diagnostics = [line for line in (stdout + '\n' + stderr).splitlines()
                       if re.search(r'Precondition failed|Assertion failed|Fatal error:', line)]
        exact = len(diagnostics) == 1 and diagnostics[0].rstrip().endswith('Precondition failed: ' + MARKER)
        mutation.update(runtime_executed=run['executed'], runtime_returncode=run['returncode'],
                        expected_marker_found=any('Precondition failed: ' + MARKER in line for line in diagnostics),
                        unique_precondition_marker=exact,
                        runtime_killed=(run['executed'] and not run['timed_out']
                                        and run['returncode'] is not None and run['returncode'] != 0 and exact))
        evidence.flush()
        if not mutation['runtime_killed']:
            raise RuntimeError('runtime mutant was not killed by the unique expected precondition')
        evidence.data.update(runtime_success=True, success=True)
        evidence.flush()
        print('PASS: runtime mutant compiled successfully and failed only at ' + MARKER)
        return 0
    except Exception:
        evidence.data.update(success=False, runtime_success=False, failure=traceback.format_exc())
        evidence.flush()
        traceback.print_exc()
        return 1
    finally:
        if temporary is not None:
            temporary.cleanup()


if __name__ == '__main__':
    sys.exit(main())
