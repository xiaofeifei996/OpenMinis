#!/usr/bin/env python3
"""Offline, literal production extraction; unavailable Swift is never runtime proof."""
import argparse
import hashlib
import json
from pathlib import Path
import re
from collections import Counter
import shutil
import subprocess
import sys
import test_auto_compact_turns as old

ROOT = Path(__file__).resolve().parents[1]
PATHS = dict(old.PATHS)
PATHS['marker'] = 'src/ios/Agent/Chat/ChatStoreModels.swift'

def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()

def runtime_labels(log, failed=False):
    """Reject partial/crashed/vacuous output; no compiler error is a kill."""
    summaries = re.findall(r'^registered assertions executed=(\d+), failures=(\d+)$', log, re.M)
    passes = re.findall(r'^PASS (.+)$', log, re.M)
    failures = re.findall(r'^FAIL (.+)$', log, re.M)
    if len(summaries) != 1:
        return None
    total, bad = map(int, summaries[0])
    if total == 0 or total != len(passes) + len(failures) or bad != len(failures):
        return None
    if not failed and bad != 0:
        return None
    return Counter(passes + failures)

def main():
    ap = argparse.ArgumentParser(__doc__)
    ap.add_argument('--static-only', action='store_true')
    ap.add_argument('--require-swift', action='store_true')
    ap.add_argument('--emit-dir', type=Path)
    args = ap.parse_args()
    out = args.emit_dir or ROOT / '.build/auto-compact-count-budget'
    out.mkdir(parents=True, exist_ok=True)
    s = {k: (ROOT / p).read_text() for k, p in old.PATHS.items()}
    manifest = {'sources': {}, 'fragments': {}, 'runtime_assertions': 0, 'mutation_kills': 0}
    for k in ('compact', 'persist', 'loop', 'message', 'openai', 'policy', 'error'):
        manifest['sources'][k] = {'path': old.PATHS[k], 'sha256': sha(s[k])}
    fragments = {}
    def take(name, key, needle, end=None):
        if end is not None:
            start = s[key].index(needle)
            text = s[key][start:s[key].index(end, start)]
        else:
            text = old.declaration(s[key], needle)
        offset = s[key].index(text)
        fragments[name] = text
        manifest['fragments'][name] = {'path': old.PATHS[key], 'sha256': sha(text),
            'char_offset': offset, 'byte_offset': len(s[key][:offset].encode()),
            'byte_length': len(text.encode()), 'line': s[key][:offset].count('\n') + 1}
        return text
    take('budget', 'compact', 'enum CompactionCountBudget')
    for name, needle in [('keepTurns', 'static let compactKeepRecentUserTurns:'),
                         ('syntheticPrefixes', 'static let syntheticUserTextPrefixes =')]:
        # Constants feed the extracted real-user selector; do not mirror them.
        lines = s['compact'].splitlines()
        matches = [line.strip() for line in lines if needle in line]
        if len(matches) != 1:
            raise ValueError('expected one production constant: ' + needle)
        text = matches[0]
        offset = s['compact'].index(text)
        fragments[name] = text
        manifest['fragments'][name] = {'path': old.PATHS['compact'], 'sha256': sha(text),
            'char_offset': offset, 'byte_offset': len(s['compact'][:offset].encode()),
            'byte_length': len(text.encode()), 'line': s['compact'][:offset].count('\n') + 1}
    take('policy', 'policy', 'enum AutoCompactTurnPolicy')
    take('error', 'error', 'enum LLMError:')
    take('rateLimit', 'error', 'struct RateLimitInfo:')
    take('wireIds', 'message', '// BEGIN WireToolId', '// END WireToolId')
    take('message', 'message', 'struct AgentMessage:')
    take('part', 'message', 'enum AgentContentPart:')
    take('reasoning', 'message', 'struct ReasoningEcho:')
    for name, key, needle in [
        ('pairing', 'persist', 'nonisolated static func pairingKey('),
        ('repair', 'persist', 'static func dropOrphanedToolParts('),
        ('realUser', 'compact', 'static func isRealUserText('),
        ('lastUser', 'compact', 'static func lastRealUserTextIndex('),
        ('walkResult', 'compact', 'struct WalkBackResult'),
        ('walk', 'compact', 'static func walkBackUserTurnsBounded('),
        ('nth', 'compact', 'static func indexOfNthFromLastUserText('),
        ('summary', 'compact', 'static func compactSummaryWrappedText('),
        ('summaryMessage', 'compact', 'static func summaryAsAgentMessage('),
        ('helpers', 'persist', 'struct EffectiveHistoryHelpers'),
        ('effective', 'persist', 'static func effectiveHistory('),
        ('providerCount', 'openai', 'func modelTurnCount('),
        ('convert', 'openai', 'func convertMessagesResponsesAPI('),
        ('sanitize', 'openai', 'static func sanitizeResponsesToolPairing('),
        ('split', 'openai', 'private static func splitResponsesAPIIds('),
        ('cap', 'openai', 'private static func capResponsesId(')]:
        take(name, key, needle)
    # Marker is extracted from its actual definition, never a behavioral mirror.
    p = ROOT / PATHS['marker']
    text = p.read_text()
    marker = old.declaration(text, 'struct CompactMarker:')
    fragments['marker'] = marker
    manifest['sources']['marker'] = {'path': str(p.relative_to(ROOT)), 'sha256': sha(text)}
    manifest['fragments']['marker'] = {'path': str(p.relative_to(ROOT)), 'sha256': sha(marker),
        'char_offset': text.index(marker), 'byte_offset': len(text[:text.index(marker)].encode()), 'byte_length': len(marker.encode())}
    checks = static_checks(s, fragments)
    manifest['static_checks'] = checks
    fixture_path = ROOT / 'scripts/fixtures/AutoCompactCountBudgetRegression.swift'
    fixture = fixture_path.read_text()
    manifest['fixture'] = {'path': str(fixture_path.relative_to(ROOT)), 'sha256': sha(fixture)}
    manifest['registered_runtime_coverage'] = [
        '80/94/95 actual provider item boundaries', 'single tool-dense round',
        'summary injection after results', 'zero warmup pin', 'invalid markers',
        'session/entry/model/credential namespaces', 'canonical mixed IDs both directions',
        'unsummarized results survive outgoing repair and token pruning',
        'reminder/callback preserve request literal', 'new real user supersedes pin',
        'no-counter frozen cache replay', 'changed warmup cannot replay relative drop',
        'minimumDrop stability', 'bounded no-progress', 'full-prefix text/tool/reasoning edits']
    source = build_source(s, fragments, fixture)
    manifest['emitted_sha256'] = sha(source)
    (out / 'main.swift').write_text(source)
    (out / 'fragments.json').write_text(json.dumps(fragments, indent=2))
    (out / 'static.log').write_text('\n'.join(('PASS ' if ok else 'FAIL ') + name for name, ok in checks.items()) + '\n')
    good = all(checks.values())
    compiler = shutil.which('swiftc')
    manifest['swift_available'] = bool(compiler)
    if args.static_only:
        manifest['execution'] = 'static-only; 0 runtime assertions, 0 mutation kills'
        good = good and not args.require_swift
    elif not compiler:
        manifest['execution'] = 'swiftc unavailable; 0 runtime assertions, 0 mutation kills'
        good = good and not args.require_swift
    else:
        status, log = old.run_swift(compiler, source, out / 'baseline')
        labels = runtime_labels(log) if status == 'passed' else None
        manifest['execution'] = status
        manifest['runtime_output_accepted'] = labels is not None
        good = good and labels is not None
        if labels is not None:
            manifest['runtime_assertions'] = sum(labels.values())
            manifest['mutations'] = mutate(compiler, source, out, labels)
            manifest['mutation_kills'] = sum(m['killed'] for m in manifest['mutations'])
            good = good and all(m['killed'] for m in manifest['mutations'])
    (out / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    print((out / 'static.log').read_text(), end='')
    print(manifest['execution'])
    print(f"runtime_assertions={manifest['runtime_assertions']} mutation_kills={manifest['mutation_kills']}")
    return 0 if good else 1

# Source binding, emitted Swift assembly and behavior-targeted mutants below.

def static_checks(s, f):
    c = old.compact
    loop, persist = c(s['loop']), c(f['effective'])
    safe = c(old.declaration(f['budget'], 'static func safeCut('))
    compact_before = c(old.declaration(s['compact'], 'func compactBefore('))
    return {
        'literal-extraction': all(v in s.get(k, '') for v, k in [(f['budget'], 'compact'), (f['effective'], 'persist'), (f['providerCount'], 'openai')]),
        'pin-real-user-not-synthetic': '!postAnchor.contains(where:Self.isRealUserText)' in persist,
        'pairing-both-ends-canonical': safe.count('AIChatViewModel.pairingKey(id)') == 3,
        'all-pruning-validates-suffix-pairing': 'safeCut(history.prefix(anchorIdx+1),remaining:preAnchorPruned+postAnchor)' in persist,
        'token-projection-exact-window': 'lettokenProjectionKey="token|"+marker.id+"|"+preAnchorPruned.map{$0.anchorId.uuidString}' in persist,
        'provider-real-converter': 'countResponsesModelTurns(convertMessagesResponsesAPI(messages))' in c(f['providerCount']),
        'provider-image-budget-before-counter': loop.count('provider.modelTurnCount(messages:self.applyRequestImageBudget($0))') == 2,
        'final-gate-before-dispatch': loop.index('letfinalModelTurns=provider.modelTurnCount(messages:contextHistory)') < loop.index('streamWithGroupFallback('),
        'scope-cheap-stamp-session-entry-model': all(x in c(old.declaration(s['compact'], 'func compactionBudgetScope(')) for x in ['cheapCredentialStamp(', 'sessionId', 'entry?.id', 'entry?.model.id']),
        'budget-window-calibration-separated': all(x in c(old.declaration(s['compact'], 'func compactionWarmUpBudgetKey(')) for x in ['resolvedContextWindow(', 'contextCalibrationRatio(', 'contextFixedTokens', 'contextEchoesReasoning']),
        'count-projection-exact-window': 'preAnchorPruned.map{$0.anchorId.uuidString}' in persist,
        'count-replay-no-counter': 'helpers.modelTurnCounter??{_in0}' in persist,
        'min-drop-frozen': 'minimumDrop:warmUpDropByMarker[key]??0' in persist,
        'zero-warmup-no-early-return': 'guard!warmUp.isEmpty' not in c(f['budget']),
        'summary-await-full-prefix': compact_before.count('snapshot(Array(agentHistory.prefix(endExclusive)))') == 3,
        'summary-await-scope-before-and-after-store': compact_before.count('compactionBudgetScope()==compactBudgetScope') >= 3,
        'marker-reject-rollback': 'deleteCompactMarker(id:marker.id)' in compact_before,
        'snapshot-real-reasoning-types': 'case.openaiReasoning(letid,letencrypted,letsummary)' in c(f['budget']) and 'summary:[String]' in c(f['reasoning']),
        'no-upstream-replay-new-handler': 'case"summary-unavailable":' in loop and 'persistErrorInfo(notice)' in loop,
        'bounded-loop': 'compactionsThisLoop<Self.maxInLoopCompactions' in loop or 'compactionsThisLoop>=Self.maxInLoopCompactions' in loop,
        'identity-cache-key-unchanged': sha(old.declaration(s['openai'], 'private static func derivePromptCacheKey(')) == old.ORIGINAL_CACHE_HASH,
    }

def build_source(s, f, fixture):
    # Minimal environmental adapters only. Budget, history, real-user/pairing,
    # actual message/part/reasoning/marker and Responses converter are literal.
    prelude = '''import Foundation
struct AppLogger {
 func info(_ text: String) {}\n func warning(_ text: String) {}\n func verbose(_ text: String) {}
}
let logger = AppLogger()
enum VisionGroupResolver { static func visionImagePathNote(linuxPath: String?) -> String? { linuxPath } }
enum Modality: Hashable { case imageInput }
struct Capabilities { var supportedModalities: Set<Modality> = [.imageInput] }
struct Model { var id = "test-model"; var capabilities = Capabilities() }
struct OpenAIProvider { var usesChatCompletionsAPI = false }
'''
    source = prelude + 'import CryptoKit\n' + old.LOCALIZATION_ADAPTER
    source += '\n'.join(f[k] for k in ('rateLimit', 'wireIds', 'error', 'policy', 'part', 'reasoning', 'message', 'marker', 'budget'))
    source += '\nenum AIChatViewModel {\n' + f['keepTurns'] + '\n' + f['syntheticPrefixes'] + '\n'
    source += '\n'.join(f[k] for k in ('pairing', 'repair', 'realUser', 'lastUser', 'walkResult', 'walk', 'nth', 'summary', 'summaryMessage', 'helpers', 'effective')) + '\n}\n'
    source += '''struct ResponsesProduction {
var provider = OpenAIProvider()
let model = Model()
let logger = AppLogger()
let reasoningUpstreamIdentity = "test-upstream"
static let responsesAPIProviderKind = "openai-responses"
private static let maxResponsesAPIIdLength = 64
'''
    source += '\n'.join(f[k] for k in ('providerCount', 'convert', 'sanitize', 'split', 'cap')) + '\n}\n' + fixture
    for text in f.values():
        assert text in source, 'production fragment must remain byte-for-byte intact'
    return source

def mutate(compiler, source, out, baseline_labels):
    mutations = [
        ('raw-call-id', 'let removedCalls = Set(dropped.flatMap { message in\n            message.parts.compactMap { part -> String? in\n                if case .toolUse(let id, _, _, _) = part { return AIChatViewModel.pairingKey(id) }; return nil', 'let removedCalls = Set(dropped.flatMap { message in\n            message.parts.compactMap { part -> String? in\n                if case .toolUse(let id, _, _, _) = part { return id }; return nil', 'mixed combined call bare result'),
        ('raw-result-id', 'let key = AIChatViewModel.pairingKey(id)', 'let key = id', 'mixed bare call combined result'),
        ('synthetic-closes-pin', '!postAnchor.contains(where: Self.isRealUserText)', '!postAnchor.contains(where: CompactionCountBudget.startsUserTurn)', 'reminder pin literal'),
        ('target-95', 'static let targetTurns = 80', 'static let targetTurns = 95', '80 headroom target'),
    ]
    results = []
    for name, before, after, assertion in mutations:
        if source.count(before) != 1:
            results.append({'name': name, 'status': 'invalid-mutant', 'killed': False})
            continue
        try:
            status, log = old.run_swift(compiler, source.replace(before, after), out / name)
        except subprocess.TimeoutExpired:
            status, log = 'timeout', ''
        labels = runtime_labels(log, failed=True) if status == 'runtime-failed' else None
        killed = labels == baseline_labels and ('FAIL ' + assertion) in log.splitlines()
        results.append({'name': name, 'status': status, 'assertion': assertion,
            'complete_runtime_output': labels is not None, 'killed': killed})
    return results

if __name__ == '__main__':
    try:
        sys.exit(main())
    except (AssertionError, ValueError, OSError, subprocess.TimeoutExpired) as exc:
        print('FAIL extraction/compile/runtime infrastructure: ' + str(exc), file=sys.stderr)
        sys.exit(1)
