#!/usr/bin/env python3
"""Offline regression for the iOS 18 TaskLocal compatibility gate.

Runtime compiles the actual production weak-self dispatch closure and @TaskLocal
property, not a handwritten replacement algorithm. The sole production-code
transformation replaces #available(iOS 18.0, *) with a fixture Bool. This exercises
both semantic branches on a Swift host, NOT real iOS availability lowering, the
back-deployed runtime, an iOS 16 crash reproduction, device behavior or performance.
No network/app/UI/ISH execution. No production edits. Compile errors are NOT kills.
"""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
AGENT = ROOT / 'src/ios/Agent/Chat/AIChatViewModel+AgentLoop.swift'
ISH = ROOT / 'src/ios/Agent/ISH/ISHExecutionCoordinator.swift'
FIXTURE = ROOT / 'scripts/fixtures/ToolExecutionTraceCompatibilityRegression.swift'
GATE = '#available(iOS 18.0, *)'
CALL = ('await self.executeSingleToolUse(\n'
        '    tu: tu, msgIdx: msgIdx, tools: toolsSnapshot, batchBudget: imageBudgetActor\n)')
GUARD = '''guard let self else {
    let cancelMsg = "<system-reminder>The session was torn down before this tool could execute.</system-reminder>"
    return (idx, ToolExecOutcome(
        toolId: tu.id, toolName: tu.name,
        resultPart: .toolResult(id: tu.id, name: tu.name, content: cancelMsg, isError: true),
        snapshotEntry: nil, snapshotItem: nil, cancelled: true
    ))
}'''
MODERN = 'if ' + GATE + ' { outcome = await ToolExecutionTrace.$toolID.withValue(toolTraceID) { ' + CALL + ' } }'
LEGACY = 'else { outcome = ' + CALL + ' }'
EXPECTED = ('group.addTask { [weak self] in ' + GUARD + ' let outcome: ToolExecOutcome '
            + MODERN + ' ' + LEGACY + ' return (idx, outcome) }')
CASE_SUFFIXES = ['exactly-once-result-and-scope', 'nested-inheritance-and-restore',
                 'cancel-before-dispatch', 'cancel-during-await',
                 'concurrent-uuid-isolation', 'weak-self-teardown']
NAMES = [mode + '/' + case for mode in ('modern', 'legacy') for case in CASE_SUFFIXES]
LIMITATIONS = (
    'Host-only extracted closure semantics with fixture Bool availability, minimal VM/outcome/handler stubs, '
    'real structured TaskGroup/TaskLocal and actor signals. Production bounded scheduling, writer ordering '
    'and result stitching are static-only checks, not full AgentLoop runtime. No actual iOS 16/17/18 '
    'availability machine code, back-deployed TaskLocal crash reproduction, device/app/ISH, or performance evidence. '
    'Legacy does not create a new binding; it may inherit an outer non-nil toolID. '
    'Fixture outer withValue scopes are test setup, not the legacy production branch.')


def sha(raw):
    return hashlib.sha256(raw if isinstance(raw, bytes) else raw.encode()).hexdigest()


# A small lexer for these anchored fragments. Comments are masked without moving
# offsets; strings are preserved for contracts and masked for balanced braces.
# This deliberately is not a general-purpose Swift parser; anchor ambiguity fails.
LEX = re.compile(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*.*?\*/', re.S)


def mask(text, strings=False):
    def replace(match):
        token = match.group()
        if token.startswith('"') and not strings:
            return token
        return ''.join('\n' if c == '\n' else ' ' for c in token)
    return LEX.sub(replace, text)


def compact(text):
    return re.sub(r'\s+', '', mask(text))


def unique_index(text, anchor):
    if text.count(anchor) != 1:
        raise ValueError('missing/ambiguous anchor: ' + anchor)
    return text.index(anchor)


def block(text, anchor):
    start = unique_index(text, anchor)
    masked = mask(text, strings=True)
    opening = masked.index('{', start)
    depth = 0
    for offset in range(opening, len(masked)):
        if masked[offset] == '{':
            depth += 1
        elif masked[offset] == '}':
            depth -= 1
            if depth == 0:
                return text[start:offset + 1]
    raise ValueError('unbalanced anchored block: ' + anchor)


def extract(agent, ish):
    dispatch = block(agent, 'group.addTask { [weak self] in')
    tasklocal = re.findall(r'^    @TaskLocal static var toolID: UUID\?[^\n]*', ish, re.M)
    if len(tasklocal) != 1 or tasklocal[0].strip() != '@TaskLocal static var toolID: UUID?':
        raise ValueError('expected unique actual ToolExecutionTrace @TaskLocal property')
    trace = block(ish, 'enum ToolExecutionTrace {')
    if tasklocal[0] not in trace:
        raise ValueError('TaskLocal property outside ToolExecutionTrace')
    return {
        'dispatch': dispatch,
        'tasklocal': tasklocal[0],
        'group-context': block(agent, 'await withTaskGroup(of: (Int, ToolExecOutcome).self) { group in'),
        'ordered-stitch': block(agent, 'for idx in 0..<toolEntries.count {'),
    }


def contracts(agent, ish):
    try:
        parts = extract(agent, ish)
    except ValueError:
        return {'source.extraction-shape': False}
    child, group, ordered = [parts[key] for key in ('dispatch', 'group-context', 'ordered-stitch')]
    c, g, order = map(compact, (child, group, ordered))
    try:
        modern = block(child, 'if #available(')
    except ValueError:
        modern = ''
    try:
        legacy = block(child, '} else {')[2:]
    except ValueError:
        legacy = ''
    bounded = '''while added - harvested >= Self.maxConcurrentTools {
        if let pair = await group.next() {
            outcomesByIndex[pair.0] = pair.1
            harvested += 1
        } else { break }
    }'''
    writers = r'''let earlierWriters = BatchToolOrder.writersBefore(index: idx, in: toolEntries.map(\.name))
    if !earlierWriters.isEmpty {'''
    wait = '''while earlierWriters.contains(where: { outcomesByIndex[$0] == nil }),
        let pair = await group.next() {
            outcomesByIndex[pair.0] = pair.1
            harvested += 1
        }'''
    drain = '''added += 1 } for await pair in group {
        outcomesByIndex[pair.0] = pair.1
        harvested += 1
    } }'''
    stitch = '''for idx in 0..<toolEntries.count {
        guard let outcome = outcomesByIndex[idx] else { continue }
        toolResultParts.append(outcome.resultPart)
        if let se = outcome.snapshotEntry { pendingSnapshots[outcome.toolId] = se }
        if let si = outcome.snapshotItem { toolSnapshots.append(si) }
        if outcome.cancelled { cancelledDuringToolExecution = true }
    }'''
    args = compact(CALL)
    return {
        'source.extraction-shape': True,
        'gate.iOS18-modern-only': mask(child).count(GATE) == 1
            and mask(child).count('#available') == 1 and compact(modern) == compact(MODERN),
        'modern.sole-tasklocal-call': c.count('ToolExecutionTrace.$toolID.withValue(') == 1
            and compact(modern).count(args) == 1,
        'legacy.direct-identical-call': compact(legacy) == compact(LEGACY),
        'legacy.no-tasklocal-push': not re.search(r'TaskLocal|withValue|[Pp]ush|toolID', mask(legacy))
            and bool(legacy),
        'dispatch.identical-arguments-and-once-per-branch': c.count(args) == 2
            and c.count('executeSingleToolUse(') == 2,
        'dispatch.weak-self-fallback': c.startswith(compact('group.addTask { [weak self] in ' + GUARD)),
        'dispatch.return-index-and-outcome': c.endswith(compact('return (idx, outcome) }')),
        'dispatch.exact-minimal-shape': c == compact(EXPECTED),
        'group.structured-not-detached': g.startswith(compact(
            'await withTaskGroup(of: (Int, ToolExecOutcome).self) { group in'))
            and g.count('group.addTask{') == 1 and 'Task.detached' not in g,
        'group.bounded-concurrency': compact(bounded) in g
            and compact('var added = 0 var harvested = 0 for (idx, tu) in toolEntries.enumerated() {') in g,
        'group.writer-dependency-ordering': compact(writers) in g and compact(wait) in g,
        'group.drain-and-counters': g.endswith(compact(drain)),
        'group.original-result-and-cancellation-order': order == compact(stitch),
        'trace.local-block-uuid': compact('''let toolTraceID = (messages.indices.contains(msgIdx) && messages[msgIdx].blocks.indices.contains(tu.blockIdx))
            ? messages[msgIdx].blocks[tu.blockIdx].id : UUID()''') in g,
        'trace.actual-optional-tasklocal': parts['tasklocal'].strip() == '@TaskLocal static var toolID: UUID?',
    }


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError('mutation target missing/ambiguous: ' + old)
    return text.replace(old, new, 1)


def negative_controls(agent, ish):
    parts = extract(agent, ish)
    child = parts['dispatch']
    legacy = block(child, '} else {')[2:]
    rebound = 'else { outcome = await ToolExecutionTrace.$toolID.withValue(toolTraceID) { ' + CALL + ' } }'
    controls = [
        ('remove-availability-gate', GATE, 'true', 'gate.iOS18-modern-only'),
        ('lower-gate-to-iOS17', GATE, '#available(iOS 17.0, *)', 'gate.iOS18-modern-only'),
        ('legacy-add-tasklocal-binding', legacy, rebound, 'legacy.no-tasklocal-push'),
        ('legacy-wrong-tool-snapshot', legacy, replace_once(legacy,
            'tools: toolsSnapshot', 'tools: []'), 'dispatch.identical-arguments-and-once-per-branch'),
        ('detach-dispatch', 'group.addTask { [weak self] in',
            'Task.detached { [weak self] in', 'group.structured-not-detached'),
        ('legacy-double-invoke', legacy, 'else { _ = ' + CALL + '; outcome = ' + CALL + ' }',
            'dispatch.identical-arguments-and-once-per-branch'),
        ('strong-self-capture', 'group.addTask { [weak self] in',
            'group.addTask { [self] in', 'dispatch.weak-self-fallback'),
        ('wrong-return-index', 'return (idx, outcome)', 'return (0, outcome)',
            'dispatch.return-index-and-outcome'),
        ('loosen-inflight-bound', 'while added - harvested >= Self.maxConcurrentTools',
            'while added - harvested > Self.maxConcurrentTools', 'group.bounded-concurrency'),
        ('drop-final-drain', 'for await pair in group {', 'for await pair in group.prefix(0) {',
            'group.drain-and-counters'),
        ('reverse-result-order', 'for idx in 0..<toolEntries.count {',
            'for idx in (0..<toolEntries.count).reversed() {', 'group.original-result-and-cancellation-order'),
        ('drop-writer-wait', 'while earlierWriters.contains(where: { outcomesByIndex[$0] == nil }),',
            'while false,', 'group.writer-dependency-ordering'),
    ]
    results = []
    for name, old, new, target in controls:
        changed = replace_once(agent, old, new)
        checks = contracts(changed, ish)
        killed = not checks.get(target, False) and not all(checks.values())
        results.append({'name': name, 'target': target, 'passed': killed})
        print(('PASS' if killed else 'FAIL') + ' static negative control: ' + name)
    return results


def build(parts, template):
    closure = parts['dispatch'][len('group.addTask '):]
    if closure.count(GATE) != 1:
        raise ValueError('expected one availability expression to transform')
    closure = closure.replace(GATE, 'fixtureModernAvailability', 1)
    for name, value in [('TASKLOCAL', parts['tasklocal']), ('DISPATCH_CLOSURE', closure)]:
        token = '/*@@' + name + '@@*/'
        if template.count(token) != 1:
            raise ValueError('missing/duplicate fixture slot: ' + token)
        template = template.replace(token, value)
    if '/*@@' in template:
        raise ValueError('unresolved fixture slot')
    return template


def manifest(sources, parts, template, program):
    fragments = []
    for name, value in parts.items():
        path = ISH if name == 'tasklocal' else AGENT
        original = sources[path]
        start = unique_index(original, value)
        offset = len(original[:start].encode())
        raw = value.encode()
        if original.encode()[offset:offset + len(raw)] != raw:
            raise ValueError('fragment is not byte-exact: ' + name)
        fragments.append({'name': name, 'path': str(path.relative_to(ROOT)),
            'start_byte': offset, 'length_bytes': len(raw),
            'end_byte_exclusive': offset + len(raw),
            'start_line': original[:start].count('\n') + 1, 'sha256': sha(raw),
            'runtime_input': name in ('dispatch', 'tasklocal')})
    return {'schema': 1, 'sources': [
        {'path': str(path.relative_to(ROOT)), 'length_bytes': len(text.encode()), 'sha256': sha(text)}
        for path, text in sources.items()], 'fragments': fragments,
        'fixture_sha256': sha(template), 'generated_swift_sha256': sha(program),
        'planned_compile_command_templates_not_execution_evidence': [
            ['swiftc', '-parse-as-library', '-swift-version', '5', optimization,
             '<emit-dir>/<variant>.swift', '-o', '<emit-dir>/<variant>']
            for optimization in ('-Onone', '-O')],
        'executed_commands_file': 'commands.json (empty when Swift runtime is skipped)',
        'transformations': [
            'Remove only the leading group.addTask space from the extracted dispatch statement; '
            'inject its entire weak-self closure as FixtureVM.makeOperation return value.',
            'Within that closure replace the unique expression #available(iOS 18.0, *) '
            'with fixtureModernAvailability (test-only Bool; true/false both exercised). '
            'No other edits to the extracted closure; preserve original comments and handler arguments.',
            'Insert the exact extracted @TaskLocal property in the same-named ToolExecutionTrace enum; '
            'omit unrelated logger/record implementation.',
            'Fixture supplies Sendable value stubs, a minimal VM handler, real structured TaskGroup '
            'scheduling and deterministic actor signals. Outer fixture withValue scopes test '
            'nested inheritance/restoration, including legacy inheritance.'],
        'limitations': LIMITATIONS, 'host': platform.platform()}


def accepted(result, failure=None):
    text = result.stdout + '\n' + result.stderr
    passes = re.findall(r'^PASS runtime: (.+)$', text, re.M)
    failures = re.findall(r'^FAIL runtime: (.*?):', text, re.M)
    if failure is not None:
        prefix = NAMES[:NAMES.index(failure)]
        return (result.returncode == 1 and passes == prefix and failures == [failure]
            and re.findall(r'^SUMMARY runtime: (.+)$', text, re.M) == [f'{len(prefix)} PASS, 1 FAIL'])
    return (result.returncode == 0 and passes == NAMES and not failures
        and re.findall(r'^SUMMARY runtime: (.+)$', text, re.M) == [f'{len(NAMES)} PASS, 0 FAIL'])


def runner_controls():
    bad = [subprocess.CompletedProcess([], 0, 'SUMMARY runtime: 12 PASS, 0 FAIL\n', ''),
           subprocess.CompletedProcess([], 1, '', 'compiler error'),
           subprocess.CompletedProcess([], -6, '', 'crash'),
           subprocess.CompletedProcess([], 0, 'FAIL runtime: modern/exactly-once-result-and-scope: bad\n'
                'SUMMARY runtime: 0 PASS, 1 FAIL\n', ''),
           subprocess.CompletedProcess([], 1, 'FAIL runtime: unregistered: bad\n'
                'SUMMARY runtime: 0 PASS, 1 FAIL\n', '')]
    results = []
    for index, result in enumerate(bad, 1):
        good = not accepted(result) and not any(accepted(result, name) for name in NAMES)
        results.append({'name': f'reject-invalid-result-{index}', 'passed': good})
        print(('PASS' if good else 'FAIL') + f' runner control: {index}')
    return results


def run_logged(command, log, timeout):
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        def text(value):
            return value.decode(errors='replace') if isinstance(value, bytes) else (value or '')
        result = subprocess.CompletedProcess(command, 124, text(error.stdout),
            text(error.stderr) + f'\nTIMEOUT after {timeout}s (not a semantic mutant kill)\n')
    log.write_text('COMMAND: ' + json.dumps(command) + '\nEXIT: ' + str(result.returncode)
        + '\nSTDOUT:\n' + result.stdout + '\nSTDERR:\n' + result.stderr)
    return result


def runtime(swiftc, parts, template, out, summary):
    commands = []
    version = run_logged([swiftc, '--version'], out / 'swift-version.log', 20)
    summary['swift_version'] = (version.stdout + version.stderr).strip()
    okay = True
    # Runtime mutants change only fixture inputs AFTER static contracts passed.
    # They must COMPILE first; only a named semantic assertion failure kills one.
    legacy = block(parts['dispatch'], '} else {')[2:]
    rebound = 'else { outcome = await ToolExecutionTrace.$toolID.withValue(toolTraceID) { ' + CALL + ' } }'
    mutants = [
        ('modern-drop-diagnostic-binding', 'modern/exactly-once-result-and-scope',
            replace_once(parts['dispatch'], '.withValue(toolTraceID)', '.withValue(nil)')),
        ('legacy-create-new-binding', 'legacy/exactly-once-result-and-scope',
            replace_once(parts['dispatch'], legacy, rebound)),
    ]
    for mode, flags in [('Onone', ['-Onone']), ('O', ['-O'])]:
        variants = [('baseline', None, parts['dispatch'])] + mutants
        for name, failure, dispatch in variants:
            prefix = mode + '-' + name
            variant_parts = dict(parts, dispatch=dispatch)
            source, binary = out / (prefix + '.swift'), out / prefix
            source.write_text(build(variant_parts, template))
            command = [swiftc, '-parse-as-library', '-swift-version', '5', *flags,
                       str(source), '-o', str(binary)]
            entry = {'variant': prefix, 'compile': command, 'run': [str(binary)],
                     'expected_failure': failure}
            commands.append(entry)
            summary['swift_compile_attempts'] += 1
            compiled = run_logged(command, out / (prefix + '-compile.log'), 180)
            entry['compile_exit'] = compiled.returncode
            if compiled.returncode != 0:
                print('FAIL compile (NOT mutant kill): ' + prefix)
                okay = False
                # No mutation evidence if baseline does not even compile.
                if failure is None:
                    break
                continue
            summary['swift_compile_successes'] += 1
            result = run_logged([str(binary)], out / (prefix + '-runtime.log'), 45)
            entry['runtime_exit'] = result.returncode
            good = accepted(result, failure)
            entry['accepted'] = good
            if failure is None:
                if good:
                    summary['runtime_baseline_cases_passed'] += len(NAMES)
                print(('PASS' if good else 'FAIL') + f' runtime baseline: {mode} '
                      + (f'{len(NAMES)} named cases' if good else '(see runtime log)'))
                if not good:
                    okay = False
                    break
            else:
                if good:
                    summary['runtime_mutant_kills'] += 1
                print(('PASS' if good else 'FAIL') + ' runtime mutant: ' + prefix
                    + (' compiled, killed by ' + failure if good else ' (NOT counted as kill)'))
                okay = good and okay
    (out / 'commands.json').write_text(json.dumps(commands, indent=2) + '\n')
    summary['runtime_status'] = 'passed' if okay else 'failed'
    return okay


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--static-only', action='store_true', help='never invoke swiftc')
    mode.add_argument('--require-swift', action='store_true', help='fail if swiftc is unavailable')
    parser.add_argument('--emit-dir', type=Path,
        default=Path('/tmp/tool-execution-trace-compatibility-regression'),
        help='manifest, extracted source, compiler/runtime logs and summary directory')
    args = parser.parse_args()
    out = args.emit_dir.resolve()
    out.mkdir(parents=True, exist_ok=True)
    summary = {'static_contracts_passed': 0, 'static_contracts_total': 0,
        'static_negative_controls_passed': 0, 'static_negative_controls_total': 0,
        'runner_controls_passed': 0, 'runner_controls_total': 0,
        'registered_runtime_cases_per_build': len(NAMES), 'registered_runtime_mutants_per_build': 2,
        'swift_compile_attempts': 0, 'swift_compile_successes': 0,
        'runtime_baseline_cases_passed': 0, 'runtime_mutant_kills': 0,
        'runtime_status': 'not-run', 'limitations': LIMITATIONS}
    exit_code = 1
    try:
        sources = {path: path.read_bytes().decode('utf-8') for path in (AGENT, ISH)}
        agent, ish, template = sources[AGENT], sources[ISH], FIXTURE.read_text()
        checks = contracts(agent, ish)
        for name, good in checks.items():
            print(('PASS' if good else 'FAIL') + ' static: ' + name)
        summary['static_contracts_total'] = len(checks)
        summary['static_contracts_passed'] = sum(checks.values())
        summary['static_contracts'] = checks
        if not all(checks.values()):
            raise ValueError('production static contracts failed; refusing runtime on changed algorithm')
        negatives = negative_controls(agent, ish)
        runners = runner_controls()
        for label, items in [('static_negative_controls', negatives), ('runner_controls', runners)]:
            summary[label] = items
            summary[label + '_total'] = len(items)
            summary[label + '_passed'] = sum(item['passed'] for item in items)
        if not all(item['passed'] for item in negatives + runners):
            raise ValueError('negative controls failed')
        parts = extract(agent, ish)
        for case in CASE_SUFFIXES:
            if template.count('"' + case + '"') < 1:
                raise ValueError('missing fixture case registration: ' + case)
        program = build(parts, template)
        report = manifest(sources, parts, template, program)
        report['runner_sha256'] = sha(Path(__file__).read_bytes())
        (out / 'source-extraction-manifest.json').write_text(json.dumps(report, indent=2) + '\n')
        for name, text in parts.items():
            (out / ('production-' + name + '.swift')).write_text(text)
        (out / 'extracted.swift').write_text(program)
        (out / 'commands.json').write_text('[]\n')
        print(f'PASS extraction: {len(parts)} byte-exact fragments; manifest: {out / "source-extraction-manifest.json"}')
        swiftc = shutil.which('swiftc')
        summary['swiftc'] = swiftc
        if args.static_only:
            summary['runtime_status'] = 'skipped-static-only'
            print('SKIP runtime: --static-only; runtime=0 (no compilation attempted)')
            exit_code = 0
        elif swiftc is None:
            summary['runtime_status'] = 'missing-required-compiler' if args.require_swift else 'skipped-no-swiftc'
            print(('FAIL' if args.require_swift else 'SKIP')
                + ' runtime: swiftc unavailable; runtime=0 (no compilation attempted)')
            exit_code = 1 if args.require_swift else 0
        else:
            exit_code = 0 if runtime(swiftc, parts, template, out, summary) else 1
    except (ValueError, OSError) as error:
        summary['error'] = str(error)
        print('FAIL validation: ' + str(error))
    finally:
        summary['exit_code'] = exit_code
        (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
        print('SUMMARY static: '
            f'{summary["static_contracts_passed"]}/{summary["static_contracts_total"]} contracts, '
            f'{summary["static_negative_controls_passed"]}/{summary["static_negative_controls_total"]} source negatives, '
            f'{summary["runner_controls_passed"]}/{summary["runner_controls_total"]} runner controls')
        print('SUMMARY runtime: '
            f'{summary["swift_compile_successes"]}/{summary["swift_compile_attempts"]} successful compilations, '
            f'{summary["runtime_baseline_cases_passed"]} baseline cases passed, '
            f'{summary["runtime_mutant_kills"]} semantic mutant kills; {summary["runtime_status"]}')
        print('LIMITATIONS: ' + LIMITATIONS)
    return exit_code


if __name__ == '__main__':
    sys.exit(main())
