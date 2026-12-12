#!/usr/bin/env python3
"""Regression-test the production speed-test scheduler/deadline (no network).

Linux: --static-only. macOS CI: compiles extracted, unmodified Swift methods
against a fake provider/catalog. This is not a Python reimplementation of the
scheduler. UIKit geometry still requires device/UI validation.
"""
from pathlib import Path
import argparse
import json
import shutil
import subprocess
import sys
import tempfile
import traceback
from types import SimpleNamespace

from speedtest_probe_clock import (Evidence, QUICK_PATH, OPTIMIZER_PATH, native_fragments,
    production_probes, check_probe_contract, build_probe_clock_program,
    first_token_mutants, run_probe_clock_test, FIRST_TOKEN_MARKER)

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--static-only', action='store_true')
parser.add_argument('--require-swift', action='store_true', help='fail closed unless Swift runtime executes')
parser.add_argument('--emit-dir', type=Path, help='persist generated Swift, provenance and actual process logs')
args = parser.parse_args()
if args.static_only and args.require_swift:
    parser.error('--static-only and --require-swift are mutually exclusive')

ROOT = Path(__file__).resolve().parents[1]
# Without --emit-dir retain the historical temporary-directory behavior.
_temporary_evidence = None if args.emit_dir else tempfile.TemporaryDirectory(prefix='speedtest-regression-')
evidence = Evidence(args.emit_dir if args.emit_dir else _temporary_evidence.name, ROOT, args)
_original_excepthook = sys.excepthook

def _persist_failure(kind, value, tb):
    evidence.data['failure'] = ''.join(traceback.format_exception(kind, value, tb))
    evidence.data['success'] = False
    evidence.data['runtime_success'] = False
    evidence.flush()
    _original_excepthook(kind, value, tb)

sys.excepthook = _persist_failure
for relative in [OPTIMIZER_PATH, QUICK_PATH, 'src/ios/Views/Providers/UnifiedModelPicker.swift',
                 'src/ios/SpeedTest.xcstrings', 'scripts/test_speedtest_regression.py',
                 'scripts/speedtest_probe_clock.py', 'scripts/speedtest_swiftui_host.py']:
    evidence.source(relative)
source = (ROOT / 'src/ios/Agent/Chat/ChatOptimizer.swift').read_text()
picker = (ROOT / 'src/ios/Views/Providers/UnifiedModelPicker.swift').read_text()
quick = (ROOT / 'src/ios/Views/Providers/ModelQuickTestSheet.swift').read_text()


def section(start, end):
    begin = source.index(start)
    return source[begin:source.index(end, begin)]


check_probe_contract(source, quick)

strings = json.loads((ROOT / 'src/ios/SpeedTest.xcstrings').read_text())['strings']
quick_success = section('    func recordSuccessfulTextQuickTest(', '    /// Measure the same complete text response')
instance_progress = section('struct InstanceSpeedTestProgress:', '@MainActor\nfinal class ModelSpeedTestStatus')
instance_button = picker[picker.index('    private struct InstanceSpeedTestButton: View'):]
instance_button = instance_button[:instance_button.index('    private func isEntryUnavailable(')]
retained_cleanup = section('        if !Task.isCancelled, !queue.isEmpty {', '        for entry in entries { latencyState.finishPending')
checks = {
    'per-instance position counts reached rows while preserving completed work':
        'var reached: Int = 0' in instance_progress
        and 'min(total,max(done,reached))' in ''.join(instance_progress.split()),
    'API button displays reached position, but spinner still follows completion':
        r'Text("\(joined.displayedPosition)/\(joined.total)")' in instance_button
        and 'if joined.done < joined.total || joined.total == 0 {' in instance_button
        and r'Text("\(joined.done)/\(joined.total)")' not in instance_button,
    'Quick Test writes completed latency live for all providers':
        'let measuredElapsed = elapsed.map { $0.isFinite && $0 > 0 } == true' in quick_success
        and 'latencyState.cache.entries[id] = elapsed' in quick_success
        # [T-probe-empty-reply] An empty reply is no longer a success: it must
        # fail with a clear reason instead of painting a green seal.
        and 'throw QuickTestError.emptyReply' in quick
        and 'Self.latencySecondsKey' in quick_success
        and 'if !speedTestStatus.running { writeLatencyCache(readLatencyCache()) }' in quick_success,
    'unstarted status takes precedence over historical seconds and timeout in finished badge':
        'if state.result.error == ChatOptimizer.notTestedStatus {' in picker
        and picker.index('if state.result.error == ChatOptimizer.notTestedStatus {')
            < picker.index('} else if let text {') < picker.index('else if state.result.isTimeout')
        and 'Text("Not tested", tableName: "SpeedTest")' in picker,
    'new timeout, latency, untested and rate-limit labels have English and both Chinese translations':
        all(strings.get(key, {}).get('localizations', {}).get(locale, {}).get('stringUnit', {}).get('value')
            for key in ['Not tested', 'Timed out', 'Speed test timed out; model availability is unknown', 'Response latency: %@',
                        'Rate limited', 'Rate limited; last successful latency: %@']
            for locale in ['en', 'zh-Hans', 'zh-Hant']),
    'throttle never presents a cached latency as a fresh success':
        'latencyState.cache.errors[id] = throttleMessage' in source
        and 'latencyState.cache.errors[entry.id] = "Rate limited"' in source
        and 'if isRateLimited {' in picker
        and picker.index('if isRateLimited {') < picker.index('} else if let text {')
        and 'Rate limited; last successful latency: ' in picker
        and 'latencyState.enqueue(id: id, error: error)' in source,
    'no real-time numeric stopwatch in the picker':
        'TimelineView(' not in picker and 'func elapsed(' not in source
        and 'case running(startedAt:' not in source,
    'both real API and group row paths mount the badge':
        'LatencyBadgeCell(entryId: entry.id, source: "group")' in picker
        and 'LatencyBadgeCell(entryId: entry.id)' in picker,
    'real app diagnostics cover probe/group/publisher/badge and main actor':
        all('"' + event + '"' in source + picker for event in
            ['response-complete', 'probe-finish', 'group-next', 'publish', 'badge-body', 'badge-mounted', 'main-actor-lag'])
        and 'events.count >= 6000' in source,
    'diagnostics are exportable without per-completion disk writes':
        'exportSpeedTestDiagnostics()' in picker and 'ModelLatencyDiagnostics.encode(snapshot)' in picker,
    'diagnostics distinguish queue waits, probe timeout policy and account cooldown':
        all('"' + event + '"' in source for event in
            ['scheduler-policy', 'enqueue', 'account-cooldown', 'account-exhausted'])
        and 'delayMs: throttleCooldown * 1000' in source,
    'default bounded parallelism and per-account cap are provider-neutral':
        'concurrency: Int = 6' in source
        and 'var accountLimit: Int { 1 }' in source
        and 'count < policy.accountLimit' in source
        and 'min(self.latencyPolicy(for: entry).accountLimit, globalLimit)' in source
        and 'let globalLimit = min(6, max(1, concurrency))' in source
        and 'source: "global:\\(globalLimit),account:1"' in source,
    'native completion has no extra default deadline; explicit caller override remains':
        'var timeout: TimeInterval? { nil }' in source
        and 'let deadline = timeout ?? policy.timeout' in source
        and 'if let deadline' in section('    func measureLatency(', '    private func performLatencyProbe(')
        and 'LatencyProbePolicy()' in section('    private func latencyPolicy(', '    private func performLatencyProbe('),
    'native shared fallback replaces the old independent first-token probe':
        'probeViaAgentPath(' not in source
        and 'TestSession.measureTextLatency(entry: entry, startedAt: start)' in source
        and 'error == "first-token timeout"' in source
        and 'if probe.retryAllowed, !exhaustedAccounts.contains(providerId)' in source,
    'generic retry contract and HTTP 429 cooldown/retry remain':
        'var retryAllowed: Bool = true' in source
        and 'else if Self.isThrottle(probe)' in source
        and 'if probe.retryAllowed, !exhaustedAccounts.contains(providerId)' in source
        and 'queue.insert(original, at: 0)' in source
        and 'blockedUntil[providerId] = ProcessInfo.processInfo.systemUptime + throttleCooldown' in source,
    'timeout is not a red failure, including legacy cached timeouts':
        'else if state.result.isTimeout' in picker
        and picker.index('else if state.result.isTimeout') < picker.index('} else if failed {')
        and 'error == "first-token timeout"' in source
        and 'Speed test timed out; model availability is unknown' in picker,
    'only nonempty text Quick Tests clear errors; measured duration writes for all providers':
        'if case .text(let text) = state, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty' in quick
        # An empty reply now fails outright rather than counting as success.
        and 'throw QuickTestError.emptyReply' in quick
        and 'let measuredElapsed = elapsed.map { $0.isFinite && $0 > 0 } == true' in quick_success
        and 'latencyState.cache.entries[id] = elapsed' in quick_success
        and 'Any successful Quick Test duration is immediately' in quick
        and 'recordSuccessfulTextQuickTest(\n                            entry: entry, elapsed: run.elapsed)' in quick
        and 'func recordSuccessfulTextQuickTest(entry: ModelEntry, elapsed: TimeInterval? = nil)' in source
        and 'validationAtStart[id] == textValidationRevisions[id, default: 0]' in source,
    'task-group scheduler helpers explicitly retain main-actor isolation':
        'withTaskGroup(of: (String, String, LatencyProbe).self) { @MainActor group in' in source
        and '@MainActor func nextReady()' in source and '@MainActor func pump()' in source,
    'no serial rendering sleep': '50_000_000' not in source and 'concurrency: 1,' not in picker,
    'single process-wide run with explicit scoped queue merge':
        'speedTestWaiters.append($0)' in source and 'requestedInstanceIds.contains($0.providerInstanceId)' in source,
    'real deadline spans the probe, not a structured task-group join':
        'race.timer = Task' in source and 'race.request = Task' in source
        and 'timeout: perEntryTimeout' in source
        and 'withTaskGroup' not in section('    func measureLatency(', '    private func performLatencyProbe('),
    'uncooperative producers retain their permits':
        'activeLatencyProbes.merging(scheduled)' in source
        and 'defer { self.activeLatencyProbes.removeValue(forKey: entry.id) }' in source,
    'late results have a single winner': 'guard !finished else { return }' in source,
    'batch bridge never adds an extra retry outside native Quick Test fallback':
        'probeViaAgentPath(' not in source
        and 'makeAgentProvider(' not in section('    private func performLatencyProbe(', '    /// All callers share one scheduler')
        and 'streamMessage(' not in section('    private func performLatencyProbe(', '    /// All callers share one scheduler'),
    'hard failures invalidate stale latency but stay soft':
        'latencyState.cache.entries.removeValue(forKey: id)' in source and 'latencyState.cache.unavailable.append' not in source,
    'badge leaf observes a stable per-entry publisher':
        '@ObservedObject private var state: ModelLatencyEntryState' in picker
        and 'optimizer.latencyState.entry(id: entryId)' in picker
        and '@Published var cache' not in source,
    'no local reference-state or disk adoption bridge':
        '@State private var badges' not in picker and 'currentLatencyBadges' not in picker,
    'empty badge is a real fixed-width layout child':
        'ZStack(alignment: .trailing) {\n                Color.clear' in picker
        and '.frame(width: 48, height: 18, alignment: .trailing)' in picker,
    'quick test has a fixed external slot':
        '.frame(width: 32, height: 32) // keep the control column' in picker,
    'background cleanup cannot overwrite an active snapshot':
        'guard !speedTestStatus.running else { return }' in source,
    'retained permits allow a bounded drain before finalizing queued work':
        all('"' + event + '"' in source for event in ['permit-drain-wait', 'permit-drain-expired']),
    'unstarted rows finish as not tested without masking a newer Quick Test':
        all(token in retained_cleanup for token in [
            'for entry in queue', 'validationAtEnqueue[id] == textValidationRevisions[id, default: 0]',
            'publish(id: id, seconds: nil, error: Self.notTestedStatus)',
            'markReached(entry)', 'complete(entry.providerInstanceId, skipped: true)']),
    'header button invokes scoped entry point, not global':
        'InstanceSpeedTestButton(instanceId: item.instance.id' in picker
        and 'ChatOptimizer.shared.speedTestInstance(' in picker,
    'partial automatic API scope stays upgradeable; explicit full scope locks before suspension':
        'let isDisabled = joined != nil && (status.includesAllAccounts || status.fullInstanceIds.contains(instanceId))' in picker
        and '@Published var fullInstanceIds: Set<String> = []' in source
        and 'speedTestStatus.fullInstanceIds = []' in source
        and source.index('speedTestStatus.fullInstanceIds.insert(instanceId)')
            < source.index('await withCheckedContinuation { speedTestWaiters.append($0) }'),
}
for name, passed in checks.items():
    print(('PASS' if passed else 'FAIL') + ': ' + name, flush=True)
assert all(checks.values())

# Generate sources and their provenance even in static/no-compiler modes.

types = section('struct ModelLatencyCache:', '/// Errors surfaced by `ChatOptimizer`.')
fields = section('    let latencyState: ModelLatencyState', '    private init()')
cache = section('    private func readLatencyCache()', '    /// All entries that are usable:')
probe = section('    private func latencyPolicy(', '    private func performLatencyProbe(')
scheduler = section('    func speedTestInstance(', '    /// Compatibility signal')
notifications = section('    static let latencyUpdatedNotification', '    /// Whether a probe failure means')
throttle = section('    private static func isThrottle(', '    /// The fastest available entry per the latency cache')

program = 'import Foundation\nimport Combine\n' + types + r'''
struct ModelEntry: Sendable { let id: String; let providerInstanceId: String }
enum ChatOptimizerSettings { static let latencyCacheKey = "speedtest-regression" }
struct TestLog { func info(_ text: String) {} }
@MainActor final class ChatOptimizer {
''' + fields + r'''
    let userDefaults = UserDefaults(suiteName: UUID().uuidString)!
    let logger = TestLog()
    var noRetry: Set<String> = []
    var maxByAccount: [String: Int] = [:]
    var automatic: [ModelEntry] = []
    var catalog: [ModelEntry] = []
    var failures: [String: String] = [:]
    var delays: [String: UInt64] = [:]
    var holdRequests = false
    var held: [String: CheckedContinuation<Void, Never>] = [:]
    var starts: [String: Int] = [:]
    var launchAccounts: [String] = []
    var realActive = 0
    var activeByAccount: [String: Int] = [:]
    var maxActive = 0
    var maxAccount = 0
    var activeCount: Int { activeLatencyProbes.count }
    init() { latencyState = ModelLatencyState(cache: ModelLatencyCache()) }
    func availableEntries() -> [ModelEntry] { automatic }
    func allEntriesAcrossAccounts() -> [ModelEntry] { catalog }
    func releaseHeld() {
        let pending = held
        held.removeAll()
        for continuation in pending.values { continuation.resume() }
    }
    private func performLatencyProbe(entry: ModelEntry, sessionId: String?, startedAt: Date) async -> LatencyProbe {
        starts[entry.id, default: 0] += 1
        launchAccounts.append(entry.providerInstanceId)
        realActive += 1
        activeByAccount[entry.providerInstanceId, default: 0] += 1
        maxActive = max(maxActive, realActive)
        maxAccount = max(maxAccount, activeByAccount[entry.providerInstanceId, default: 0])
        maxByAccount[entry.providerInstanceId] = max(maxByAccount[entry.providerInstanceId, default: 0],
                                                    activeByAccount[entry.providerInstanceId, default: 0])
        defer {
            realActive -= 1
            activeByAccount[entry.providerInstanceId, default: 0] -= 1
        }
        if holdRequests {
            // Intentionally ignores cancellation, like a stuck stream opener.
            await withCheckedContinuation { held[entry.id] = $0 }
        } else {
            try? await Task.sleep(nanoseconds: delays[entry.id] ?? 3_000_000)
        }
        if let error = failures[entry.id] {
            return LatencyProbe(seconds: nil, error: error, retryAllowed: !noRetry.contains(entry.id))
        }
        return LatencyProbe(seconds: 0.3, error: nil)
    }
''' + cache + probe + scheduler + notifications + throttle + '\n}\n'
production_harness = program
# Evaluate the exact production button predicate in Swift alongside the real
# scheduler, so this regression fails if partial coverage disables the UI again.
button_disabled = instance_button.split('let isDisabled = ', 1)[1].split('\n', 1)[0]
button_spinner = instance_button.split('if let joined {', 1)[1].split('if ', 1)[1].split(' {', 1)[0]
program += '''
@MainActor func apiButtonDisabled(_ optimizer: ChatOptimizer, _ instanceId: String) -> Bool {
    let status = optimizer.speedTestStatus
    let joined = status.running ? status.instances[instanceId] : nil
    return ''' + button_disabled + '''
}
@MainActor func apiButtonShowsSpinner(_ joined: InstanceSpeedTestProgress) -> Bool {
    return ''' + button_spinner + '''
}
'''
program += r'''
// All waits observe fake-provider starts/holds, not a guessed scheduling delay.
// The scheduler, progress type and deadline implementation above are unmodified
// production Swift; only the provider response is controlled by this harness.
@MainActor func waitFor(_ description: String, timeout: TimeInterval = 2,
                        _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        precondition(Date() < deadline, "Timed out waiting for \(description)")
        try await Task.sleep(nanoseconds: 1_000_000)
    }
}
@MainActor func waitForHeld(_ optimizer: ChatOptimizer, _ id: String,
                           attempt: Int = 1, timeout: TimeInterval = 2) async throws {
    try await waitFor("\(id) attempt \(attempt) to actually start and hold", timeout: timeout) {
        optimizer.starts[id] == attempt && optimizer.held[id] != nil
    }
}
func assertProgressBounds(_ statuses: [String: InstanceSpeedTestProgress]) {
    for value in statuses.values {
        assert(value.total >= 0 && value.done >= 0 && value.done <= value.total)
        assert(value.reached >= 0 && value.reached <= value.total)
        assert(value.skipped >= 0 && value.skipped <= value.done)
        assert(value.displayedPosition == min(value.total, max(value.done, value.reached)))
        assert(value.displayedPosition >= value.done && value.displayedPosition <= value.total)
    }
}
@MainActor func assertInstanceProgress(_ optimizer: ChatOptimizer, _ instanceId: String,
                                       done: Int, reached: Int, total: Int, skipped: Int = 0) {
    guard let value = optimizer.speedTestStatus.instances[instanceId] else {
        preconditionFailure("Missing progress for \(instanceId)")
    }
    assert(value.done == done && value.reached == reached && value.total == total
        && value.skipped == skipped, "Unexpected progress for \(instanceId): \(value)")
    assertProgressBounds([instanceId: value])
}
func entries(_ count: Int, accounts: Int = 4) -> [ModelEntry] {
    (0..<count).map { ModelEntry(id: "m\($0)", providerInstanceId: "a\($0 % accounts)") }
}
// Start with four *visible* previous results. The same production deadline runs
// in both branches; only the fake producer's continuation release differs.
@MainActor func fourRowTimeout(releaseOnTimeout: Bool) async throws {
    let optimizer = ChatOptimizer()
    let rows = entries(4, accounts: 1)
    let other = ModelEntry(id: "outside", providerInstanceId: "other")
    optimizer.catalog = rows + [other]
    for entry in optimizer.catalog { optimizer.latencyState.cache.entries[entry.id] = 9.5 }
    let leaves = rows.map { optimizer.latencyState.entry(id: $0.id) }
    let outside = optimizer.latencyState.entry(id: other.id)
    let outsideRevision = outside.revision
    assert(leaves.allSatisfy { $0.result.seconds == 9.5 })
    optimizer.holdRequests = true
    var observedTimeout = false
    let subscription = leaves[0].$result.sink { result in
        guard result.phase == .finished, result.isTimeout else { return }
        observedTimeout = true
        assert(optimizer.held[rows[0].id] != nil && optimizer.activeCount == 1)
        assert(optimizer.starts == [rows[0].id: 1])
        assert(leaves.dropFirst().allSatisfy {
            $0.result.phase == .queued && $0.result.seconds == nil && !$0.result.isTimeout
        })
        if releaseOnTimeout {
            // Resuming here cannot release the MainActor permit inline. The
            // scheduler must yield/re-pump, rather than finalize the queue now.
            optimizer.holdRequests = false
            optimizer.releaseHeld()
        } else {
            optimizer.recordSuccessfulTextQuickTest(entry: rows[3], elapsed: 2.75)
        }
    }
    let begin = ProcessInfo.processInfo.systemUptime
    await optimizer.speedTestAll(sessionId: nil, perEntryTimeout: 0.2, instanceId: "a0")
    assert(ProcessInfo.processInfo.systemUptime - begin < 5, "retained permit stranded the batch")
    assert(observedTimeout && leaves[0].result.isTimeout && leaves[0].result.seconds == nil)
    assert(optimizer.maxAccount == 1 && !optimizer.speedTestStatus.running)
    assertInstanceProgress(optimizer, "a0", done: 4, reached: 4, total: 4, skipped: releaseOnTimeout ? 0 : 3)
    assert(outside.revision == outsideRevision && outside.result.seconds == 9.5)
    assert(optimizer.latencyState.cache.entries[other.id] == 9.5)
    if releaseOnTimeout {
        assert(optimizer.starts == Dictionary(uniqueKeysWithValues: rows.map { ($0.id, 1) }))
        assert(leaves.dropFirst().allSatisfy {
            $0.result.phase == .finished && $0.result.seconds == 0.3 && $0.result.error == nil
        })
    } else {
        assert(optimizer.starts == [rows[0].id: 1] && optimizer.activeCount == 1)
        for index in 1...2 {
            let result = leaves[index].result
            assert(result.phase == .finished && result.seconds == nil && !result.isTimeout)
            assert(result.error == ChatOptimizer.notTestedStatus)
        }
        // Reconstruct the leaf registry from the actual batch-end disk write:
        // re-opening must not turn historical latency into a fresh result.
        let stored = try JSONDecoder().decode(ModelLatencyCache.self,
            from: optimizer.userDefaults.data(forKey: ChatOptimizerSettings.latencyCacheKey)!)
        let reopened = ModelLatencyState(cache: stored)
        for index in 1...2 {
            assert(reopened.entry(id: rows[index].id).result == leaves[index].result)
        }
        assert(reopened.entry(id: rows[3].id).result.seconds == 2.75)
        assert(reopened.entry(id: other.id).result == outside.result)
        assert(stored.unavailable.isEmpty)
        assert(leaves[3].result.seconds == 2.75 && leaves[3].result.error == nil)
        optimizer.releaseHeld()
        try await waitFor("late first producer to exit") { optimizer.activeCount == 0 }
        assert(leaves[0].result.isTimeout && optimizer.starts == [rows[0].id: 1])
    }
    withExtendedLifetime(subscription) {}
}
@main struct Tests {
    @MainActor static func main() async throws {
        try await fourRowTimeout(releaseOnTimeout: true)
        try await fourRowTimeout(releaseOnTimeout: false)
        print("PASS: four cached rows, short/retained permit, scoped and newer Quick Test results")
        // 100 models across eight accounts: the actual scheduler reaches all six
        // global slots while keeping every provider instance serial, publishes
        // before completion, and never re-probes a duplicate catalog row.
        let parallel = ChatOptimizer()
        parallel.catalog = entries(100, accounts: 8) + entries(1)
        parallel.automatic = parallel.catalog
        var sawLive = false
        var progress: [(Int, Int)] = []
        let firstLeaf = parallel.latencyState.entry(id: "m0")
        let unrelatedLeaf = parallel.latencyState.entry(id: "not-tested")
        var unrelatedPublishes = 0
        let unrelatedSubscription = unrelatedLeaf.$result.dropFirst().sink { _ in unrelatedPublishes += 1 }
        let subscription = firstLeaf.$result.sink { result in
            if result.seconds != nil && parallel.latencyState.cache.entries.count < 100 && parallel.speedTestStatus.running {
                sawLive = true
            }
        }
        await parallel.speedTestAll(sessionId: nil, includeAllAccounts: true) { done, total in
            progress.append((done, total))
        }
        assert(parallel.maxActive == 6 && parallel.maxAccount == 1)
        assert(parallel.starts.count == 100 && parallel.starts.values.allSatisfy { $0 == 1 })
        assert(parallel.latencyState.cache.entries.count == 100 && sawLive)
        assert(progress.last!.0 == 100 && progress.last!.1 == 100)
        let durable = try JSONDecoder().decode(ModelLatencyCache.self,
            from: parallel.userDefaults.data(forKey: ChatOptimizerSettings.latencyCacheKey)!)
        assert(durable.entries == parallel.latencyState.cache.entries)
        assert(parallel.latencyState.entry(id: "m0") === firstLeaf && unrelatedPublishes == 0)
        withExtendedLifetime((subscription, unrelatedSubscription)) {}
        print("PASS: 100 actual Swift probes, stable per-entry publishers, no unrelated invalidation, durable final cache")

        // Manual "all" always remeasures cached successes. A user-selected
        // value above the policy cap is clamped to six global slots, while
        // eight accounts still remain serial independently.
        let repeated = ChatOptimizer()
        repeated.catalog = entries(16, accounts: 8)
        for entry in repeated.catalog { repeated.delays[entry.id] = 20_000_000 }
        await repeated.speedTestAll(sessionId: nil, concurrency: 99, includeAllAccounts: true)
        assert(repeated.maxActive == 6 && repeated.maxAccount == 1)
        assert(repeated.starts.values.allSatisfy { $0 == 1 })
        let firstManualCache = repeated.latencyState.cache.entries
        await repeated.speedTestAll(sessionId: nil, concurrency: 99, includeAllAccounts: true)
        assert(repeated.starts.count == 16 && repeated.starts.values.allSatisfy { $0 == 2 })
        assert(repeated.latencyState.cache.entries == firstManualCache)
        print("PASS: repeated manual all remeasures cached successes; concurrency 99 clamps to six")

        // A single API must not fall back to availableEntries or all accounts.
        let scoped = ChatOptimizer()
        scoped.catalog = entries(12, accounts: 3)
        scoped.automatic = scoped.catalog
        await scoped.speedTestInstance(instanceId: "a1", sessionId: nil)
        assert(Set(scoped.starts.keys) == Set(scoped.catalog.filter { $0.providerInstanceId == "a1" }.map(\.id)))
        assert(scoped.speedTestStatus.instances["a1"]?.done == 4)
        assert(scoped.speedTestStatus.instances["a1"]?.total == 4)
        assert(scoped.speedTestStatus.instances["a0"] == nil)
        await scoped.speedTestInstance(instanceId: "unknown", sessionId: nil)
        assert(scoped.starts.count == 4 && !scoped.speedTestStatus.running)
        print("PASS: API-only request includes exactly its catalog entries; empty API never expands scope")

        // Automatic available-only probes may already include a0, but a tap
        // must still add its hidden/disabled catalog rows, not other APIs'.
        let partial = ChatOptimizer()
        partial.catalog = entries(12, accounts: 3)
        partial.automatic = Array(partial.catalog.prefix(2)) // m0/a0, m1/a1
        partial.holdRequests = true
        let partialRun = Task { @MainActor in await partial.speedTestAll(sessionId: nil) }
        for _ in 0..<1000 {
            if partial.held.count == 2 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        assert(partial.held.count == 2 && partial.speedTestStatus.running)
        assert(partial.speedTestStatus.instances["a0"]?.total == 1)
        assert(partial.speedTestStatus.fullInstanceIds.isEmpty)
        assert(!apiButtonDisabled(partial, "a0") && !apiButtonDisabled(partial, "a2"))
        let upgradeAPI = Task { @MainActor in await partial.speedTestInstance(instanceId: "a0", sessionId: nil) }
        for _ in 0..<1000 {
            if partial.speedTestStatus.fullInstanceIds.contains("a0") { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        // The explicit scope locks before waiting for any held probe; a1's
        // automatic partial scope remains enabled and global scope stays false.
        assert(partial.speedTestStatus.fullInstanceIds == Set(["a0"]))
        assert(apiButtonDisabled(partial, "a0") && !apiButtonDisabled(partial, "a1"))
        assert(!partial.speedTestStatus.includesAllAccounts)
        let duplicateAPI = Task { @MainActor in await partial.speedTestInstance(instanceId: "a0", sessionId: nil) }
        for _ in 0..<20 { await Task.yield() }
        partial.holdRequests = false
        partial.releaseHeld()
        await partialRun.value
        await upgradeAPI.value
        await duplicateAPI.value
        let expectedPartial = Set(partial.catalog.filter { $0.providerInstanceId == "a0" }.map(\.id) + ["m1"])
        assert(Set(partial.starts.keys) == expectedPartial && partial.starts.values.allSatisfy { $0 == 1 })
        assertInstanceProgress(partial, "a0", done: 4, reached: 4, total: 4)
        assertInstanceProgress(partial, "a1", done: 1, reached: 1, total: 1)
        assert(partial.speedTestStatus.instances["a2"] == nil)
        assert(!apiButtonDisabled(partial, "a0") && partial.maxActive <= 6 && partial.maxAccount <= 1)
        // A later automatic batch must not inherit the previous explicit lock.
        partial.holdRequests = true
        let nextPartial = Task { @MainActor in await partial.speedTestAll(sessionId: nil) }
        for _ in 0..<1000 {
            if partial.held.count == 2 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        assert(partial.held.count == 2 && partial.speedTestStatus.fullInstanceIds.isEmpty)
        assertInstanceProgress(partial, "a0", done: 0, reached: 1, total: 1)
        assertInstanceProgress(partial, "a1", done: 0, reached: 1, total: 1)
        assert(!apiButtonDisabled(partial, "a0"))
        partial.holdRequests = false
        partial.releaseHeld()
        await nextPartial.value
        print("PASS: automatic partial -> full single-API upgrade, pre-await button lock, no unrelated API expansion or duplicates, independent progress, next-batch reset")

        // Two API requests plus duplicate taps merge without probing a third API.
        let apiMerge = ChatOptimizer()
        apiMerge.catalog = entries(18, accounts: 3)
        apiMerge.automatic = apiMerge.catalog
        apiMerge.holdRequests = true
        let apiA = Task { @MainActor in await apiMerge.speedTestInstance(instanceId: "a0", sessionId: nil) }
        for _ in 0..<20 { await Task.yield() }
        let apiB = Task { @MainActor in await apiMerge.speedTestInstance(instanceId: "a1", sessionId: nil) }
        let apiDuplicate = Task { @MainActor in await apiMerge.speedTestInstance(instanceId: "a0", sessionId: nil) }
        for _ in 0..<20 { await Task.yield() }
        assert(apiMerge.speedTestStatus.instances["a1"] != nil)
        apiMerge.holdRequests = false
        apiMerge.releaseHeld()
        await apiA.value
        await apiB.value
        await apiDuplicate.value
        assert(apiMerge.starts.count == 12 && apiMerge.starts.values.allSatisfy { $0 == 1 })
        assert(apiMerge.launchAccounts.allSatisfy { $0 == "a0" || $0 == "a1" })
        assert(apiMerge.speedTestStatus.instances["a0"]?.done == 6)
        assert(apiMerge.speedTestStatus.instances["a1"]?.done == 6)
        assert(apiMerge.maxAccount <= 1 && apiMerge.maxActive <= 6)
        print("PASS: API/API merging, independent progress, duplicate taps, no third-API traffic")

        // A global request can upgrade an API run; an API request can join it.
        let apiGlobal = ChatOptimizer()
        apiGlobal.catalog = entries(12, accounts: 3)
        apiGlobal.holdRequests = true
        let firstAPI = Task { @MainActor in await apiGlobal.speedTestInstance(instanceId: "a0", sessionId: nil) }
        for _ in 0..<20 { await Task.yield() }
        let allAPI = Task { @MainActor in await apiGlobal.speedTestAll(sessionId: nil, includeAllAccounts: true) }
        let joiningAPI = Task { @MainActor in await apiGlobal.speedTestInstance(instanceId: "a2", sessionId: nil) }
        for _ in 0..<20 { await Task.yield() }
        assert(apiGlobal.speedTestStatus.includesAllAccounts)
        assert(apiButtonDisabled(apiGlobal, "a0") && apiButtonDisabled(apiGlobal, "a2"))
        apiGlobal.holdRequests = false
        apiGlobal.releaseHeld()
        await firstAPI.value
        await allAPI.value
        await joiningAPI.value
        assert(apiGlobal.starts.count == 12 && apiGlobal.starts.values.allSatisfy { $0 == 1 })
        assert(apiGlobal.speedTestStatus.instances.values.allSatisfy { $0.done == $0.total && $0.total == 4 })
        assert(apiGlobal.maxActive <= 6 && apiGlobal.maxAccount == 1)
        print("PASS: API/global upgrade and global/API join share one queue without duplicate probes")

        // The extracted production value keeps completion independent from
        // display position, including skipped work and defensive clamping.
        var display = InstanceSpeedTestProgress()
        assert(display.reached == 0 && display.displayedPosition == 0)
        display.total = 7
        display.done = 3
        display.reached = 1
        assert(display.displayedPosition == 3)
        display.reached = 20
        assert(display.displayedPosition == 7)
        display.total = 0
        assert(display.displayedPosition == 0)
        display.total = 7
        display.done = 6
        display.reached = 7
        assert(display.displayedPosition == 7 && apiButtonShowsSpinner(display))
        display.done = 7
        assert(!apiButtonShowsSpinner(display))

        // Artificially hold EVERY response on one seven-row account. Advancing
        // one continuation at a time proves position changes at the real next
        // dispatch, never at enqueue and never by pretending a request finished.
        let positions = ChatOptimizer()
        positions.catalog = entries(7, accounts: 1) + entries(1, accounts: 1)
        positions.holdRequests = true
        var positionFrames: [InstanceSpeedTestProgress] = []
        var completionFrames: [(Int, Int)] = []
        let positionSubscription = positions.speedTestStatus.$instances.sink { statuses in
            assertProgressBounds(statuses)
            if let value = statuses["a0"] { positionFrames.append(value) }
        }
        let positionRun = Task { @MainActor in
            await positions.speedTestAll(sessionId: nil, includeAllAccounts: true) {
                completionFrames.append(($0, $1))
            }
        }
        for position in 1...7 {
            let id = "m\(position - 1)"
            try await waitForHeld(positions, id)
            assertInstanceProgress(positions, "a0", done: position - 1, reached: position, total: 7)
            assert(positions.starts.count == position && positions.starts.values.allSatisfy { $0 == 1 })
            assert(positions.latencyState.cache.entries.count == position - 1)
            assert(completionFrames.last!.0 == position - 1 && completionFrames.last!.1 == 7)
            assert(apiButtonShowsSpinner(positions.speedTestStatus.instances["a0"]!))
            assert(positionFrames.contains { $0.done == position - 1 && $0.reached == position })
            positions.held.removeValue(forKey: id)!.resume()
        }
        await positionRun.value
        assertInstanceProgress(positions, "a0", done: 7, reached: 7, total: 7)
        assert(completionFrames.last!.0 == 7 && completionFrames.last!.1 == 7)
        assert(!apiButtonShowsSpinner(positions.speedTestStatus.instances["a0"]!))
        assert(positions.maxAccount == 1 && positions.starts.count == 7)
        assert(positionFrames.contains { $0.total == 7 && $0.done == 0 && $0.reached == 0 })
        assert(zip(positionFrames, positionFrames.dropFirst()).allSatisfy { $0.0.reached <= $0.1.reached })
        withExtendedLifetime(positionSubscription) {}
        print("PASS: real serial dispatch publishes 1/7 before first completion, 2/7 only at second start, through 7/7 while still spinning, then done=7; duplicate catalog row counted once")

        // Hold account B's first request while A advances through ALL seven.
        // Then reverse the roles: neither account may borrow the other's starts,
        // completed count or total, even when A has already reached its end.
        let independent = ChatOptimizer()
        independent.catalog = entries(14, accounts: 2)
        independent.holdRequests = true
        let independentSubscription = independent.speedTestStatus.$instances.sink {
            assertProgressBounds($0)
        }
        let independentRun = Task { @MainActor in
            await independent.speedTestAll(sessionId: nil, includeAllAccounts: true)
        }
        try await waitForHeld(independent, "m0")
        try await waitForHeld(independent, "m1")
        assertInstanceProgress(independent, "a0", done: 0, reached: 1, total: 7)
        assertInstanceProgress(independent, "a1", done: 0, reached: 1, total: 7)
        for account in 0..<2 {
            for position in 1...7 {
                let id = "m\((position - 1) * 2 + account)"
                try await waitForHeld(independent, id)
                assertInstanceProgress(independent, "a\(account)",
                    done: position - 1, reached: position, total: 7)
                assertInstanceProgress(independent, account == 0 ? "a1" : "a0",
                    done: account == 0 ? 0 : 7, reached: account == 0 ? 1 : 7, total: 7)
                independent.held.removeValue(forKey: id)!.resume()
            }
            try await waitFor("account a\(account) to finish") {
                independent.speedTestStatus.instances["a\(account)"]?.done == 7
            }
        }
        await independentRun.value
        assertInstanceProgress(independent, "a0", done: 7, reached: 7, total: 7)
        assertInstanceProgress(independent, "a1", done: 7, reached: 7, total: 7)
        assert(independent.starts.count == 14 && independent.starts.values.allSatisfy { $0 == 1 })
        assert(independent.maxAccount == 1 && independent.maxActive == 2)
        withExtendedLifetime(independentSubscription) {}
        print("PASS: two real seven-row accounts advance independently with all published positions bounded")

        // A SINGLE account is strictly serial and never consumes more than one
        // request slot.
        let single = ChatOptimizer()
        single.catalog = entries(12, accounts: 1)
        await single.speedTestAll(sessionId: nil, includeAllAccounts: true)
        assert(single.maxActive == 1 && single.maxAccount == 1)
        print("PASS: single-account concurrency cap")

        // Eleven models on each of two accounts remain serial per account,
        // while a third account uses another global slot.
        let multiAccount = ChatOptimizer()
        let accountA = (0..<11).map { ModelEntry(id: "aa\($0)", providerInstanceId: "account-A") }
        let accountB = (0..<11).map { ModelEntry(id: "ab\($0)", providerInstanceId: "account-B") }
        let accountC = (0..<8).map { ModelEntry(id: "ac\($0)", providerInstanceId: "account-C") }
        multiAccount.catalog = accountA + accountB + accountC
        await multiAccount.speedTestAll(sessionId: nil, includeAllAccounts: true)
        assert(multiAccount.starts.count == 30 && multiAccount.starts.values.allSatisfy { $0 == 1 })
        assert(multiAccount.maxByAccount["account-A"] == 1 && multiAccount.maxByAccount["account-B"] == 1)
        assert(multiAccount.maxByAccount["account-C"] == 1 && multiAccount.maxActive == 3)
        assert(multiAccount.speedTestStatus.instances["account-A"]?.done == 11)
        assert(multiAccount.latencyState.cache.entries.count == 30)
        print("PASS: multi-account batches stay serial per account and use independent global slots")

        // Slow completed replies must not inherit the former 12s TTFT budget.
        // The provider delay is only a scheduler fixture; canonical EOF semantics
        // are exercised separately by speedtest_probe_clock.py's native methods.
        let slowService = ChatOptimizer()
        let slowEntry = ModelEntry(id: "slow-reply", providerInstanceId: "slow-service")
        slowService.catalog = [slowEntry]
        slowService.delays[slowEntry.id] = 12_200_000_000
        let explicitDeadline = ChatOptimizer()
        explicitDeadline.catalog = [slowEntry]
        explicitDeadline.delays[slowEntry.id] = 12_200_000_000
        assert(LatencyProbePolicy().timeout == nil && LatencyProbePolicy().accountLimit == 1)
        let explicitRun = Task { @MainActor in
            await explicitDeadline.speedTestAll(sessionId: nil, perEntryTimeout: 0.04, includeAllAccounts: true)
        }
        await slowService.speedTestAll(sessionId: nil, includeAllAccounts: true)
        await explicitRun.value
        assert(slowService.latencyState.cache.entries[slowEntry.id] != nil)
        assert(slowService.latencyState.cache.errors[slowEntry.id] == nil)
        assert(explicitDeadline.latencyState.entry(id: slowEntry.id).result.isTimeout)
        assert(explicitDeadline.latencyState.cache.entries[slowEntry.id] == nil)
        assert(explicitDeadline.latencyState.cache.unavailable.isEmpty)
        assert(slowService.latencyState.cache.unavailable.isEmpty)
        print("PASS: 12.2s completed scheduler reply has no extra default deadline; explicit short override still times out softly")

        // Start automatic, then upgrade manually from two independent callers.
        // Both join the SAME run; hidden/disabled extra catalog entries are added.
        let joined = ChatOptimizer()
        joined.catalog = entries(8, accounts: 4)
        joined.automatic = Array(joined.catalog.prefix(4))
        for entry in joined.catalog { joined.delays[entry.id] = 30_000_000 }
        var totals: [(Int, Int)] = []
        let automatic = Task { @MainActor in
            await joined.speedTestAll(sessionId: nil) { totals.append(($0, $1)) }
        }
        try await Task.sleep(nanoseconds: 5_000_000)
        let manual = Task { @MainActor in
            await joined.speedTestAll(sessionId: nil, includeAllAccounts: true)
        }
        let duplicate = Task { @MainActor in
            await joined.speedTestAll(sessionId: nil, includeAllAccounts: true)
        }
        await manual.value
        await automatic.value
        await duplicate.value
        assert(joined.starts.count == 8 && joined.starts.values.allSatisfy { $0 == 1 })
        assert(totals.last!.0 == 8 && totals.last!.1 == 8)
        assert(!joined.speedTestStatus.running && joined.maxActive <= 6)
        // A newly attached/reopened leaf gets the whole CURRENT snapshot at once.
        var reopened: Double?
        let reopenedLeaf = joined.latencyState.entry(id: "m0").$result.sink { reopened = $0.seconds }
        assert(reopened == 0.3)
        withExtendedLifetime(reopenedLeaf) {}
        print("PASS: automatic/manual upgrade, cross-picker reentry, reopened leaf replay")

        // Success -> failure -> recovery: no stale success may hide a failure;
        // errors stay UI-only and must never populate the hard-unavailable list.
        let soft = ChatOptimizer()
        soft.catalog = entries(1, accounts: 1)
        soft.latencyState.cache.entries["m0"] = 9
        soft.failures["m0"] = "network unavailable"
        await soft.speedTestAll(sessionId: nil, includeAllAccounts: true)
        assert(soft.latencyState.cache.entries["m0"] == nil)
        assert(soft.latencyState.cache.errors["m0"] == "network unavailable")
        assert(soft.latencyState.cache.unavailable.isEmpty)
        soft.failures.removeAll()
        await soft.speedTestAll(sessionId: nil, includeAllAccounts: true)
        assert(soft.latencyState.cache.entries["m0"] != nil && soft.latencyState.cache.errors["m0"] == nil)
        print("PASS: stale-success invalidation, soft failure and recovery")

        // Quick Test measures completed response latency and immediately
        // updates the stable leaf and durable cache for any provider.
        let liveAccount = ChatOptimizer()
        let liveAccountEntry = ModelEntry(id: "live-model", providerInstanceId: "account-live")
        liveAccount.catalog = [liveAccountEntry]
        liveAccount.latencyState.cache.entries[liveAccountEntry.id] = 8.1
        let liveAccountLeaf = liveAccount.latencyState.entry(id: liveAccountEntry.id)
        liveAccount.recordSuccessfulTextQuickTest(entry: liveAccountEntry, elapsed: 4.0)
        assert(liveAccountLeaf.result.seconds == 4.0)
        assert(liveAccount.latencyState.cache.entries[liveAccountEntry.id] == 4.0)
        let liveAccountDurable = try JSONDecoder().decode(ModelLatencyCache.self,
            from: liveAccount.userDefaults.data(forKey: ChatOptimizerSettings.latencyCacheKey)!)
        assert(liveAccountDurable.entries[liveAccountEntry.id] == 4.0)
        let liveOrdinary = ChatOptimizer()
        let liveOrdinaryEntry = ModelEntry(id: "glm-flash", providerInstanceId: "glm-instance")
        liveOrdinary.catalog = [liveOrdinaryEntry]
        liveOrdinary.latencyState.cache.entries[liveOrdinaryEntry.id] = 3.0
        let liveOrdinaryLeaf = liveOrdinary.latencyState.entry(id: liveOrdinaryEntry.id)
        liveOrdinary.recordSuccessfulTextQuickTest(entry: liveOrdinaryEntry, elapsed: 4.0)
        assert(liveOrdinaryLeaf.result.seconds == 4.0)
        assert(liveOrdinary.latencyState.cache.entries[liveOrdinaryEntry.id] == 4.0)
        let liveOrdinaryDurable = try JSONDecoder().decode(ModelLatencyCache.self,
            from: liveOrdinary.userDefaults.data(forKey: ChatOptimizerSettings.latencyCacheKey)!)
        assert(liveOrdinaryDurable.entries[liveOrdinaryEntry.id] == 4.0)
        print("PASS: Quick Test publishes completed latency to the live row and durable cache for all providers")

        // A successful TEXT smoke test clears only this entry's old failure.
        // Without a measured duration, it preserves any existing probe value.
        let verified = ChatOptimizer()
        let verifiedEntry = ModelEntry(id: "verified", providerInstanceId: "account-verified")
        verified.catalog = [verifiedEntry]
        verified.latencyState.cache.errors = ["verified": "first-token timeout", "other": "failure"]
        verified.latencyState.cache.unavailable = ["verified"]
        let verifiedLeaf = verified.latencyState.entry(id: "verified")
        assert(verifiedLeaf.result.isTimeout)
        verified.recordSuccessfulTextQuickTest(entry: verifiedEntry)
        assert(verifiedLeaf.result.error == nil && verifiedLeaf.result.seconds == nil)
        assert(verified.latencyState.cache.entries.isEmpty && verified.latencyState.cache.unavailable.isEmpty)
        assert(verified.latencyState.cache.errors["other"] == "failure")
        let verifiedDurable = try JSONDecoder().decode(ModelLatencyCache.self,
            from: verified.userDefaults.data(forKey: ChatOptimizerSettings.latencyCacheKey)!)
        assert(verifiedDurable.errors["verified"] == nil)
        verified.latencyState.cache.entries["verified"] = 1.7
        verified.recordSuccessfulTextQuickTest(entry: verifiedEntry)
        assert(verifiedLeaf.result.seconds == 1.7)
        verified.holdRequests = true
        verified.failures["verified"] = "old failed probe"
        let oldRun = Task { @MainActor in await verified.speedTestAll(sessionId: nil, includeAllAccounts: true) }
        for _ in 0..<1000 { if verified.held.count == 1 { break }; await Task.yield() }
        assert(verified.held.count == 1)
        verified.recordSuccessfulTextQuickTest(entry: verifiedEntry)
        assert(verifiedLeaf.result.phase == .running)
        verified.releaseHeld()
        await oldRun.value
        assert(verifiedLeaf.result.error == nil && verifiedLeaf.result.seconds == 1.7)
        verified.holdRequests = false
        await verified.speedTestAll(sessionId: nil, includeAllAccounts: true)
        assert(verifiedLeaf.result.error == "old failed probe" && verifiedLeaf.result.seconds == nil)
        print("PASS: text Quick Test clears exact failure, persists, preserves measured TTFT and supersedes older probe failures only")

        // A failed text Quick Test must clear a stale success and publish the
        // timeout state immediately; an already-running older success must not
        // restore its latency when it completes later.
        let quickFailed = ChatOptimizer()
        let quickFailedEntry = ModelEntry(id: "quick-failed", providerInstanceId: "quick-failed-account")
        quickFailed.catalog = [quickFailedEntry]
        quickFailed.latencyState.cache.entries[quickFailedEntry.id] = 2.7
        let quickFailedLeaf = quickFailed.latencyState.entry(id: quickFailedEntry.id)
        quickFailed.recordFailedTextQuickTest(entry: quickFailedEntry,
            error: NSError(domain: "quick-test", code: 1,
                           userInfo: [NSLocalizedDescriptionKey: "Request timed out"]))
        assert(quickFailedLeaf.result.seconds == nil && quickFailedLeaf.result.isTimeout)
        assert(quickFailed.latencyState.cache.entries[quickFailedEntry.id] == nil)
        assert(quickFailed.latencyState.cache.errors[quickFailedEntry.id] == "first-token timeout")
        let quickFailedDurable = try JSONDecoder().decode(ModelLatencyCache.self,
            from: quickFailed.userDefaults.data(forKey: ChatOptimizerSettings.latencyCacheKey)!)
        assert(quickFailedDurable.entries[quickFailedEntry.id] == nil)
        assert(quickFailedDurable.errors[quickFailedEntry.id] == "first-token timeout")

        let racingQuickFailure = ChatOptimizer()
        let racingEntry = ModelEntry(id: "racing-quick-failure", providerInstanceId: "racing-account")
        racingQuickFailure.catalog = [racingEntry]
        racingQuickFailure.latencyState.cache.entries[racingEntry.id] = 3.4
        let racingLeaf = racingQuickFailure.latencyState.entry(id: racingEntry.id)
        racingQuickFailure.holdRequests = true
        let racingBatch = Task { @MainActor in
            await racingQuickFailure.speedTestAll(sessionId: nil, includeAllAccounts: true)
        }
        for _ in 0..<1000 { if racingQuickFailure.held[racingEntry.id] != nil { break }; await Task.yield() }
        assert(racingQuickFailure.held[racingEntry.id] != nil)
        racingQuickFailure.recordFailedTextQuickTest(entry: racingEntry,
            error: NSError(domain: "quick-test", code: 2,
                           userInfo: [NSLocalizedDescriptionKey: "Request rejected"]))
        assert(racingLeaf.result.seconds == nil && racingLeaf.result.error == "Quick Test failed")
        racingQuickFailure.holdRequests = false
        racingQuickFailure.releaseHeld()
        await racingBatch.value
        assert(racingLeaf.result.seconds == nil && racingLeaf.result.error == "Quick Test failed")
        assert(racingQuickFailure.latencyState.cache.entries[racingEntry.id] == nil)
        print("PASS: failed Quick Test clears stale latency immediately and supersedes older in-flight success")

        // A generic HTTP 429 exhausts that account for this run; the next
        // account completes and no hard-unavailable result is recorded.
        let delivered = ChatOptimizer()
        delivered.catalog = (0..<11).map { ModelEntry(id: "limited\($0)", providerInstanceId: "limited-account") }
            + [ModelEntry(id: "healthy", providerInstanceId: "healthy-account")]
        delivered.failures["limited0"] = "HTTP 429 rate limited"
        delivered.noRetry = ["limited0"]
        await delivered.speedTestAll(sessionId: nil, includeAllAccounts: true)
        assert(delivered.starts["limited0"] == 1 && delivered.starts.count == 2)
        assert(delivered.speedTestStatus.instances["limited-account"]?.skipped == 11)
        assert(delivered.latencyState.cache.errors["limited0"] == "Rate limited")
        assert(delivered.latencyState.cache.errors["healthy"] == nil)
        assert(delivered.latencyState.cache.unavailable.isEmpty)
        print("PASS: generic account HTTP 429 does not retry a denied request and skips only that account")

        // Permanently rate-limited account is retried once after cooldown, then
        // skipped. The healthy account must finish BEFORE that cooldown ends.
        let throttled = ChatOptimizer()
        let bad = (0..<7).map { ModelEntry(id: "bad\($0)", providerInstanceId: "rate") }
        let good = (0..<4).map { ModelEntry(id: "good\($0)", providerInstanceId: "good") }
        let safeAccount = [ModelEntry(id: "safe0", providerInstanceId: "safe-account")]
        throttled.catalog = bad + good + safeAccount
        for entry in bad + safeAccount { throttled.failures[entry.id] = "HTTP 429 rate limited" }
        throttled.latencyState.cache.entries["bad0"] = 1.2
        throttled.holdRequests = true
        var rateFrames: [InstanceSpeedTestProgress] = []
        let rateSubscription = throttled.speedTestStatus.$instances.sink { statuses in
            assertProgressBounds(statuses)
            if let value = statuses["rate"] { rateFrames.append(value) }
        }
        var finalProgress = (0, 0)
        let throttleRun = Task { @MainActor in
            await throttled.speedTestAll(sessionId: nil, includeAllAccounts: true) { finalProgress = ($0, $1) }
        }
        try await waitForHeld(throttled, "bad0")
        assertInstanceProgress(throttled, "rate", done: 0, reached: 1, total: 7)
        throttled.holdRequests = false
        throttled.releaseHeld()
        try await waitFor("healthy account to finish while both throttled accounts cool down") {
            good.allSatisfy { throttled.latencyState.cache.entries[$0.id] != nil }
                && throttled.latencyState.cache.errors["bad0"] == "Rate limited"
                && throttled.latencyState.cache.errors["safe0"] == "Rate limited"
        }
        assert(throttled.speedTestStatus.running && throttled.starts["bad0"] == 1)
        assertInstanceProgress(throttled, "rate", done: 0, reached: 1, total: 7)
        assertInstanceProgress(throttled, "good", done: 4, reached: 4, total: 4)
        // Keep the real eight-second production cooldown, then hold the SECOND
        // actual attempt so a duplicated reached count cannot hide in a fast 429.
        throttled.holdRequests = true
        try await waitForHeld(throttled, "bad0", attempt: 2, timeout: 12)
        assertInstanceProgress(throttled, "rate", done: 0, reached: 1, total: 7)
        assert(rateFrames.allSatisfy { $0.reached <= 1 && $0.done == 0 })
        throttled.holdRequests = false
        throttled.releaseHeld()
        await throttleRun.value
        assert(throttled.maxAccount <= 1 && throttled.starts.values.allSatisfy { $0 <= 2 })
        assert(throttled.starts["bad0"] == 2)
        assert((1..<7).allSatisfy { throttled.starts["bad\($0)"] == nil })
        assert(throttled.latencyState.cache.errors["bad0"] == "Rate limited")
        assert((1..<7).allSatisfy { throttled.latencyState.cache.errors["bad\($0)"] == "Rate limited" })
        assert(throttled.latencyState.cache.errors["safe0"] == "Rate limited")
        assert(throttled.latencyState.cache.unavailable.isEmpty)
        assert(throttled.latencyState.cache.entries["bad0"] == 1.2)
        assert(finalProgress.0 == 12 && finalProgress.1 == 12 && throttled.speedTestStatus.skipped == 8)
        assertInstanceProgress(throttled, "rate", done: 7, reached: 7, total: 7, skipped: 7)
        assertInstanceProgress(throttled, "good", done: 4, reached: 4, total: 4)
        assertInstanceProgress(throttled, "safe-account", done: 1, reached: 1, total: 1, skipped: 1)
        for position in 2...7 {
            assert(rateFrames.contains {
                $0.reached == position && $0.done == position && $0.skipped == position
            })
        }
        assert(zip(rateFrames, rateFrames.dropFirst()).allSatisfy { $0.0.reached <= $0.1.reached })
        assert(throttled.maxByAccount["safe-account"] == 1 && throttled.starts["safe0"] == 2)
        withExtendedLifetime(rateSubscription) {}
        print("PASS: actual repeated 429 keeps reached=1/done=0 at retry; skipped pump rows publish positions 2...7 and finish done=7/skipped=7, healthy account proceeds independently")

        // A stream opener that ignores cancellation MUST NOT hold the scheduler
        // hostage or be replaced by unbounded new requests. Late success cannot
        // overwrite a timeout or any next run's in-memory cache.
        let stuck = ChatOptimizer()
        stuck.catalog = entries(6, accounts: 1)
        stuck.holdRequests = true
        var stuckProgress = (0, 0)
        let begin = Date()
        await stuck.speedTestAll(sessionId: nil, perEntryTimeout: 0.02, includeAllAccounts: true) {
            stuckProgress = ($0, $1)
        }
        // Includes a bounded wait for the cancelled opener to drain (not an
        // immediate return or a fresh wait budget for every queued sibling).
        assert(Date().timeIntervalSince(begin) < 2)
        assert(stuck.starts.count == 1 && stuck.activeCount == 1 && stuck.maxAccount == 1)
        assert(stuckProgress.0 == 6 && stuckProgress.1 == 6 && stuck.speedTestStatus.skipped == 5)
        assert(stuck.speedTestStatus.instances["a0"]?.displayedPosition == 6)
        assertProgressBounds(stuck.speedTestStatus.instances)
        assert(stuck.latencyState.entry(id: "m0").result.isTimeout)
        assert(stuck.catalog.dropFirst().allSatisfy {
            let result = stuck.latencyState.entry(id: $0.id).result
            return result.error == ChatOptimizer.notTestedStatus && !result.isTimeout && result.seconds == nil
        })
        assert(stuck.latencyState.cache.entries.isEmpty && stuck.latencyState.cache.unavailable.isEmpty)
        await stuck.speedTestAll(sessionId: nil, perEntryTimeout: 0.02, includeAllAccounts: true)
        assert(stuck.starts.count == 1 && stuck.speedTestStatus.skipped == 6)
        assert(stuck.speedTestStatus.instances["a0"]?.displayedPosition == 6)
        assertProgressBounds(stuck.speedTestStatus.instances)
        stuck.releaseHeld()
        for _ in 0..<20 { await Task.yield() }
        assert(stuck.activeCount == 0 && stuck.latencyState.cache.entries.isEmpty)
        print("PASS: hard deadline without task join, retained account permits, no overlap/late-cache overwrite")

        // A second ordinary account exercises the same permit invariant with
        // a larger queue and an explicit short deadline.
        let accountStuck = ChatOptimizer()
        accountStuck.catalog = (0..<11).map { ModelEntry(id: "st\($0)", providerInstanceId: "stuck-account") }
        accountStuck.holdRequests = true
        await accountStuck.speedTestAll(sessionId: nil, perEntryTimeout: 0.02, includeAllAccounts: true)
        assert(accountStuck.starts.count == 1 && accountStuck.activeCount == 1)
        assert(accountStuck.speedTestStatus.skipped == 10)
        assert(accountStuck.latencyState.entry(id: "st0").result.isTimeout)
        await accountStuck.speedTestAll(sessionId: nil, perEntryTimeout: 0.02, includeAllAccounts: true)
        assert(accountStuck.starts.count == 1 && accountStuck.speedTestStatus.skipped == 11)
        accountStuck.releaseHeld()
        for _ in 0..<100 { await Task.yield() }
        assert(accountStuck.activeCount == 0 && accountStuck.latencyState.cache.entries.isEmpty)
        print("PASS: explicit deadline override, retained single account permit and late-result rejection")

        // The same guarantee holds globally, across many different accounts.
        let globallyStuck = ChatOptimizer()
        globallyStuck.catalog = entries(10, accounts: 10)
        globallyStuck.holdRequests = true
        await globallyStuck.speedTestAll(sessionId: nil, perEntryTimeout: 0.02, includeAllAccounts: true)
        assert(globallyStuck.maxActive == 6 && globallyStuck.activeCount == 6)
        assert(globallyStuck.starts.count == 6 && globallyStuck.speedTestStatus.skipped == 4)
        await globallyStuck.speedTestAll(sessionId: nil, perEntryTimeout: 0.02, includeAllAccounts: true)
        assert(globallyStuck.starts.count == 6)
        globallyStuck.releaseHeld()
        for _ in 0..<20 { await Task.yield() }
        assert(globallyStuck.activeCount == 0)
        print("PASS: retained global permits across noncooperative timeout and subsequent runs")

        // Cancellation is not a model defect and must not dispatch more models.
        let cancelled = ChatOptimizer()
        cancelled.catalog = entries(30, accounts: 8)
        cancelled.holdRequests = true
        let cancellationSubscription = cancelled.speedTestStatus.$instances.sink {
            assertProgressBounds($0)
        }
        let cancellable = Task { @MainActor in
            await cancelled.speedTestAll(sessionId: nil, includeAllAccounts: true)
        }
        for index in 0..<6 { try await waitForHeld(cancelled, "m\(index)") }
        let cancellationSnapshot = cancelled.speedTestStatus.instances
        assert(cancelled.starts.count == 6 && cancelled.activeCount == 6)
        for account in 0..<8 {
            assertInstanceProgress(cancelled, "a\(account)", done: 0,
                reached: account < 6 ? 1 : 0, total: account < 6 ? 4 : 3)
        }
        cancellable.cancel()
        await cancellable.value
        assert(cancelled.starts.count == 6 && !cancelled.speedTestStatus.running)
        assert(cancelled.speedTestStatus.instances == cancellationSnapshot)
        assert(cancelled.latencyState.cache.errors.isEmpty && cancelled.speedTestStatus.skipped == 0)
        // These producers ignore cancellation: releasing their continuations
        // must not create new dispatches, completion credit or late progress.
        cancelled.releaseHeld()
        try await waitFor("cancelled producers to release their retained permits") { cancelled.activeCount == 0 }
        assert(cancelled.speedTestStatus.instances == cancellationSnapshot)
        let preCancelled = Task { @MainActor in
            await cancelled.speedTestAll(sessionId: nil, includeAllAccounts: true)
        }
        preCancelled.cancel()
        await preCancelled.value
        assert(cancelled.starts.count == 6 && cancelled.speedTestStatus.instances == cancellationSnapshot)
        withExtendedLifetime(cancellationSubscription) {}
        print("PASS: in-flight/pre-start cancellation freezes bounded per-account reached/done, no red failures, no extra dispatch or late progress")
        print("PASS: all production speed-test runtime regressions")
    }
}
'''
# Persist generation before ANY compilation: compile failures still leave the
# exact scheduler/native programs and full source-fragment provenance behind.
scheduler_swift = evidence.artifact('SpeedTestRegression.swift', program)
clock_program = build_probe_clock_program(source, production_harness)
evidence.artifact('ProbeClockRegression.swift', clock_program)
for name, fragment in [('scheduler-types', types), ('optimizer-fields', fields),
                       ('cache-methods', cache), ('deadline-and-policy', probe),
                       ('scheduler', scheduler), ('notification-constants', notifications),
                       ('throttle-classifier', throttle)]:
    assert fragment in program and fragment in clock_program
    evidence.fragment(name, OPTIMIZER_PATH, source, fragment,
                      ['SpeedTestRegression.swift', 'ProbeClockRegression.swift'])
for name, fragment in [('api-button-disabled-expression', button_disabled),
                       ('api-button-spinner-expression', button_spinner)]:
    assert fragment in program
    evidence.fragment(name, 'src/ios/Views/Providers/UnifiedModelPicker.swift', picker,
                      fragment, ['SpeedTestRegression.swift'])
pieces, text_case = native_fragments(quick)
for name, fragment in list(zip(['measurement-type', 'canonical-measurement', 'session-id',
                                'plain-provider-factory', 'native-plain-probe',
                                'native-agent-probe', 'native-errors'], pieces)) + [('native-text-case', text_case)]:
    assert fragment in clock_program
    evidence.fragment(name, QUICK_PATH, quick, fragment, ['ProbeClockRegression.swift'])
evidence.fragment('canonical-batch-bridge', OPTIMIZER_PATH, source,
                  production_probes(source), ['ProbeClockRegression.swift'])
for name, mutant in first_token_mutants(clock_program, quick).items():
    evidence.artifact('Mutant-' + name + '.swift', mutant)
    evidence.data['mutations'][name] = {
        'source_contract_checked': True, 'compile_success': False,
        'runtime_executed': False, 'runtime_returncode': None,
        'runtime_killed': False, 'expected_marker': FIRST_TOKEN_MARKER,
        'expected_marker_found': False, 'observed_pass_count': 0,
        'scope': 'One production loop changed in the exact positive native program; no runtime claim until compiled AND marker-verified',
    }
evidence.data['static_contracts_passed'] = True
evidence.flush()
if args.static_only:
    evidence.data['success'] = True  # Static success ONLY; runtime flags stay false.
    evidence.flush()
    print('SKIP: Swift runtime and SwiftUI/device geometry (--static-only; runtime_executed=false, runtime_success=false)')
    print('SKIP: two source-contract-checked first-token mutants; NO runtime mutation claim')
    raise SystemExit(0)
if not evidence.data['swiftc']:
    raise RuntimeError('swiftc unavailable: runtime tests NOT run; use --static-only on Linux')

binary = evidence.directory / 'speedtest-regression'
evidence.require('scheduler.compile', [evidence.data['swiftc'], '-swift-version', '5',
                 '-parse-as-library', str(scheduler_swift), '-o', str(binary)], 90)
evidence.require('scheduler.run', [str(binary)], 90,
                 'PASS: all production speed-test runtime regressions')
run_probe_clock_test(source, production_harness, evidence.directory,
                     evidence=evidence, program=clock_program)
# Preserve the existing real SwiftUI host test unchanged. Route its subprocesses
# through the same recorder without globally replacing subprocess.run.
import speedtest_swiftui_host as swiftui_host
_original_ui_subprocess = swiftui_host.subprocess

def _record_ui_process(command, check=True, timeout=90):
    compiling = '-o' in command
    if compiling:
        ui_swift = Path(command[command.index('-o') - 1])
        evidence.artifact(ui_swift.name, ui_swift.read_text())
    name = 'swiftui.compile' if compiling else 'swiftui.run'
    record = evidence.require(name, command, timeout)
    return subprocess.CompletedProcess(command, record['returncode'])

try:
    swiftui_host.subprocess = SimpleNamespace(run=_record_ui_process)
    swiftui_host.run_swiftui_test(production_harness, picker, evidence.directory)
finally:
    swiftui_host.subprocess = _original_ui_subprocess
evidence.data['runtime_success'] = True
evidence.data['success'] = True
evidence.flush()
print('PASS: runtime evidence persisted at ' + str(evidence.directory / 'manifest.json'))
