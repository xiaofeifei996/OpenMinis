#!/usr/bin/env python3
"""Quick Test text streaming: static guards + exact Swift source fixture, no network."""
import argparse
import hashlib
import json
import shutil
import subprocess
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'
p = argparse.ArgumentParser()
p.add_argument('--require-swift', action='store_true')
p.add_argument('--emit-dir', default='build/quicktest-streaming')
a = p.parse_args()
source = (IOS/'Views/Providers/ModelQuickTestSheet.swift').read_text()
core = source.split('// BEGIN QuickTestTextStream\n',1)[1].split('// END QuickTestTextStream',1)[0]
run = source.split('@MainActor\nfinal class TestRun:',1)[1].split('// MARK: - Concurrent session',1)[0]
run = '@MainActor\nfinal class TestRun:'+run
session = source.split('final class TestSession: ObservableObject {',1)[1]
properties = session.split('    init(entry:',1)[0]
lifecycle = session.split('    func runAllIfNeeded()',1)[1].split('    // MARK: - Per-kind test',1)[0]
lifecycle = '    func runAllIfNeeded()'+lifecycle
text_impl = session.split('    private static func performTest(',1)[1].split('        case .imageGen:',1)[0]
text_impl = '    private static func performTest('+text_impl
checks = []
def check(ok, label):
    if not ok: raise SystemExit('FAIL '+label)
    checks.append(label)
    print('PASS '+label)
check('provider.streamMessage(' in core and '.sendMessage(' not in source, 'text test always requests streaming, no non-stream probe')
check('maxTokens: 128, temperature: nil' in core, 'short prompt and token limit unchanged')
check('makeProvider: { try await quickTestProvider(for: entry) }' in text_impl, 'fresh-session factory shared by UI and debug test')
check('try await performTest(kind, entry: entry)' in source, 'debug endpoint uses the same streaming implementation')
check('now() - start' in core and 'ProcessInfo.processInfo.systemUptime' in lifecycle and 'Date()' not in source, 'first text and total use one monotonic origin')
check('!delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty' in core, 'empty and whitespace deltas do not trigger first text')
check('progress.text += delta' in core and 'progress.firstTextLatency == nil' in core, 'delta whitespace preserved and first text captured once')
check('case .started, .usage:' in core and 'case .finished:' in core, 'metadata and optional stop reason are not first text')
check('guard progress.sawFinished else { throw Failure.incomplete }' in core, 'unmarked EOF is not silently green')
check(core.count('try Task.checkCancellation()') >= 4, 'cancellation checked around factory, stream and EOF')
check('run.streamingText = progress.text' in lifecycle and 'run.firstTextLatency = progress.firstTextLatency' in lifecycle, 'partial text and TTFT published during the run')
check('@Published private(set) var isRunning = false' in properties and 'isRunning = !tasks.isEmpty' in lifecycle, 'toolbar observes published active-task state')
check('tasks[run.id] = Task' in lifecycle and 'self?.finished(run.id, generation: token)' in lifecycle, 'task handles retained and removed at completion')
check(lifecycle.index('generation = UUID()') < lifecycle.index('for task in tasks.values { task.cancel() }'), 'old generation invalidated before cancellation')
check('self.generation == token' in lifecycle and 'guard generation == token else { return }' in lifecycle, 'stale progress, completion and cleanup fenced')
check('.onDisappear { model.cancelAll() }' in source and 'model.cancelAll()\n                        dismiss()' in source, 'Done and gesture dismissal cancel requests')
check('run.firstTextLatency = nil' in lifecycle and 'run.streamingText = ""' in lifecycle and 'run.elapsed = 0' in lifecycle, 'rerun resets text and both timings')
check('if run.elapsed > 0 {' in source and 'First text' not in source and 'Total time' not in source, 'card shows one total-seconds badge, no separate first-text row')
check('case .failure(let message):\n            Text(message)' in source and 'replyText(' not in source, 'card renders only the final reply and error text')
check('text.isEmpty ? AppLocalized("(empty reply)") : text' in text_impl, 'completed empty reply keeps legacy explicit placeholder')
catalog = json.loads((IOS/'Localizable.xcstrings').read_text())['strings']
assert 'First text' not in catalog and 'Total time' not in catalog, 'retired timing labels removed from the catalog'
for key in ['The test stream ended without a completion event. The reply may be incomplete.']:
    check(all(catalog[key]['localizations'][lang]['stringUnit']['value'] for lang in ['en','zh-Hans','zh-Hant']), 'localized '+key)
legacy = (IOS/'MinisTests/Standalone/OpenCodeSessionHeaderTests.swift').read_text()
check('makeProvider: { try await quickTestProvider(for: entry) }' in legacy, 'legacy OpenCode structure guard updated')
print(f'STATIC QUICKTEST: {len(checks)}/{len(checks)}')

# Compile the exact production stream consumer, state and lifecycle. Only
# platform dependencies and factory injection are stubbed, not the algorithms.
support = (ROOT/'scripts/fixtures/QuickTestStreamingSupport.swift').read_text()
regression = (ROOT/'scripts/fixtures/QuickTestStreamingRegression.swift').read_text()
protocol = (IOS/'Providers/LLMProvider.swift').read_text()
types = (IOS/'Providers/LLMTypes.swift').read_text()
chunk = types.split('enum LLMStreamChunk: Sendable {',1)[1].split('\n}',1)[0]
chunk = 'enum LLMStreamChunk: Sendable {'+chunk+'\n}'
static_entry = session.split('    static func performTestStatic(',1)[1].split('    /// [T-quicktest-opencode-session]',1)[0]
static_entry = '    static func performTestStatic('+static_entry
session_id = '    static func quickTestSessionId() -> String { UUID().uuidString }'
stub_session = '@MainActor\nfinal class TestSession: ObservableObject {'+properties+'''
    init(kinds: [ModelQuickTestSheet.Kind] = [.text]) {
        self.entry = ModelEntry()
        self.runs = kinds.map { TestRun(kind: $0) }
    }
    static func quickTestProvider(for entry: ModelEntry) async throws -> any LLMProvider {
        try await FixtureEnvironment.makeProvider()
    }
'''+lifecycle+static_entry+session_id+'\n'+text_impl+'''
        default:
            return try await FixtureEnvironment.otherTest()
        }
    }
}
'''
harness = '\n\n'.join([support,protocol,chunk,core,run,stub_session,regression])
out = ROOT/a.emit_dir
out.mkdir(parents=True,exist_ok=True)
harness_path = out/'QuickTestStreamingRegression.swift'
harness_path.write_text(harness)
report = {'scope':'Static guards; actual Swift runtime pending','static_checks':len(checks),
          'source_sha256':hashlib.sha256(source.encode()).hexdigest(),
          'extracted_core_sha256':hashlib.sha256(core.encode()).hexdigest(),
          'harness_sha256':hashlib.sha256(harness.encode()).hexdigest()}
(out/'summary.json').write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP QuickTest Swift runtime: swiftc unavailable (NOT a runtime pass)')
    raise SystemExit(1 if a.require_swift else 0)
exe = out/'quicktest-streaming-test'
compile_result = subprocess.run([swiftc,'-swift-version','5','-parse-as-library',str(harness_path),'-o',str(exe)],text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=120)
(out/'compile.log').write_text(compile_result.stdout)
print(compile_result.stdout,end='')
if compile_result.returncode: raise SystemExit(compile_result.returncode)
result = subprocess.run([str(exe)],text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=60)
(out/'runtime.log').write_text(result.stdout)
print(result.stdout,end='')
if result.returncode: raise SystemExit(result.returncode)
assert 'RUNTIME QUICKTEST:' in result.stdout
report['scope'] = 'Static guards + production-source Swift runtime fixture (UI/framework stubs, no network)'
report['runtime_summary'] = [line for line in result.stdout.splitlines() if 'RUNTIME QUICKTEST:' in line][0]
report['swiftc'] = subprocess.check_output([swiftc,'--version'],text=True).strip()
(out/'summary.json').write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
