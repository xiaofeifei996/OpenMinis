#!/usr/bin/env python3
"""Offline picker regression: exact production fragments plus value-model harness.
No SwiftUI/full-store runtime or real credential/persistence I/O.
--static-only never claims runtime evidence. --require-swift fails without swiftc.
Mutant kills require successful compile AND the named runtime assertion failing.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
PICKER = ROOT / 'src/ios/Views/Providers/UnifiedModelPicker.swift'
SESSION = ROOT / 'src/ios/Views/Providers/SessionModelPicker.swift'
SCORER = ROOT / 'src/ios/Views/Providers/ModelSearchScorer.swift'
STORE = ROOT / 'src/ios/Providers/ProviderConfigStore.swift'
CHAT_VIEW = ROOT / 'src/ios/Views/Chat/AIChatView/AIChatView.swift'
STREAMING_UI = ROOT / 'src/ios/Agent/Chat/AIChatViewModel+StreamingUI.swift'
FIXTURE = ROOT / 'scripts/fixtures/ModelPickerPerformanceRegression.swift'

def sha(data):
    return hashlib.sha256(data).hexdigest()

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--static-only', action='store_true')
    ap.add_argument('--require-swift', action='store_true')
    ap.add_argument('--emit-dir', type=Path, default=Path('/tmp/model-picker-performance-validation'))
    args = ap.parse_args()
    out = args.emit_dir.resolve()
    out.mkdir(parents=True, exist_ok=True)
    picker, session, scorer, fixture = [p.read_text() for p in (PICKER, SESSION, SCORER, FIXTURE)]
    checks, fragments = [], []
    def check(name, ok):
        checks.append({'id': name, 'passed': bool(ok)})
        print(('PASS ' if ok else 'FAIL ') + name)
    def extract(path, start, end, name, baseline_input=True):
        raw = path.read_bytes()
        a = raw.index(start.encode()) if start else 0
        b = raw.index(end.encode(), a) if end else len(raw)
        fragment = raw[a:b]
        fragments.append({'name': name, 'source': str(path.relative_to(ROOT)),
            'source_sha256': sha(raw), 'fragment_sha256': sha(fragment),
            'byte_start': a, 'byte_end_exclusive': b,
            'line_start': raw[:a].count(b'\n') + 1,
            'line_end': raw[:b].count(b'\n') + 1,
            'baseline_input': baseline_input})
        (out / (name + '.swift')).write_bytes(fragment)
        return fragment.decode()
    helpers = extract(PICKER, '// [T-model-picker-performance] BEGIN pure helpers',
        '// [T-model-picker-performance] END pure helpers', 'production-helpers')
    store = STORE.read_text()
    # Exact observer + epoch + test initializer, with fixture-only value models,
    # Published wrapper and inert gate dependencies. Not an app/store UI runtime.
    store_property = extract(STORE, '    @Published private(set) var config: ProviderConfig {',
        '\n    /// [T-composer-typing-lag] Positions', 'production-config-property')
    store_epoch = extract(STORE, '    private(set) var configEpoch:',
        '\n\n    private let fileURL:', 'production-config-epoch')
    store_revision = extract(STORE, '    private(set) var configRevision:',
        '\n\n    /// In-memory replacement', 'production-save-revision')
    store_init = extract(STORE, '    init(fileURL: URL) {',
        '\n    /// Async DB open', 'production-test-init')
    sync_assignment = extract(STORE, '        config = deduped\n',
        '        // [T-icloud-fresh-restore-provider-groups]', 'production-sync-assignment')
    group_projection = extract(PICKER, '    private func buildVisibleGroups() -> [ModelGroup] {',
        '    // MARK: - Body', 'production-group-projection')
    store_save = extract(STORE, '    private func save() {',
        '    /// [T-backup-restore-tombstone]', 'integration-save', False)
    store_sync = extract(STORE, '    func applyMergedConfigFromSync(',
        '    static func dedupeEntriesByModel(', 'integration-sync', False)
    store_harness = ('final class PickerConfigReplacementHarness {\n' + store_property
        + store_epoch + '\n' + store_revision + '\n'
        + '    private var entryIndex: Int?\n    private let fileURL: URL\n'
        + '    private var lastSavedSnapshot: ProviderConfig?\n'
        + '    static var seed = ProviderConfig.empty\n'
        + '    static func load(from: URL) -> ProviderConfig { seed }\n'
        + store_init + '\n'
        + '    func replaceFromSyncWithoutSave(_ deduped: ProviderConfig) {\n'
        + sync_assignment + '    }\n'
        + '    var modelGroups: [ModelGroup] { config.modelGroups }\n'
        + '    func group(for id: String) -> ModelGroup? { config.modelGroups.first { $0.id == id } }\n'
        + '    func entry(for id: String) -> Entry? { config.modelEntries.first { $0.id == id } }\n}\n')
    group_harness = ('final class PickerGroupProjectionHarness {\n'
        + '    let store: PickerConfigReplacementHarness\n'
        + '    var config = FixtureGroupConfig()\n    var debouncedSearch = ""\n'
        + '    init(store: PickerConfigReplacementHarness) { self.store = store }\n'
        + '    private func matchScore(_ text: String, query: String) -> Int { ModelSearchScorer.score(text, query: query) }\n'
        + group_projection
        + '    func read() -> [ModelGroup] { buildVisibleGroups() }\n}\n')
    scorer_fragment = extract(SCORER, '', '', 'production-scorer')
    refresh = extract(PICKER, '    // ProviderInstance is an immutable value snapshot',
        '    private func seedCollapse()', 'integration-refresh', False)
    extract(SESSION, 'private struct SessionModelPickerContent:',
        '// MARK: - Compact Display Helper', 'integration-session', False)
    extract(PICKER, '    private func candidateEntries(',
        '    // MARK: - Search', 'integration-candidates', False)
    quota = extract(ROOT / 'src/ios/Views/Providers/QuotaPickerHints.swift', '', '', 'integration-quota-leaves', False)
    quota_store = extract(ROOT / 'src/ios/Providers/Quota/QuotaStore.swift', '', '', 'integration-quota-store', False)
    coordinator = extract(ROOT / 'src/ios/Providers/Quota/NativeBalanceRefreshCoordinator.swift', '', '', 'integration-balance-coordinator', False)
    section_load = extract(PICKER, '    private func loadSections()',
        '    private func publishMemberReasons()', 'integration-sections', False)
    body = picker.split('struct UnifiedModelPicker: View', 1)[1].split('var body: some View {', 1)[1].split('.searchable(', 1)[0]
    search_update = picker.split('private func updateSearchProjection()', 1)[1].split('// MARK: - Groups', 1)[0]
    reason = picker.split('private func computeMemberUnavailableReason(', 1)[1].split('\n    }', 1)[0]
    member = picker.split('private func memberUnavailableReason(', 1)[1].split('\n    }', 1)[0]
    check('static.body-reads-projection', 'ForEach(cappedEntriesByInstance' in body and 'totalSearchMatches' in body)
    check('static.body-no-whole-pool-or-credentials', not any(x in body for x in ['buildSections(', 'candidateEntries(', '.sorted', 'hasAnyCredential', 'computeHasAnyCredential', 'Keychain']))
    check('static.member-dictionary-only', 'memberReasons[entryId]' in member and 'computeMemberUnavailableReason' not in member)
    check('static.reason-no-keychain', 'credentialAvailability[instance.id]' in reason and 'hasAnyCredential' not in reason and 'Keychain' not in reason)
    check('static.single-config-snapshot', 'let snapshot = store.config' in section_load and 'buildSections(snapshot: snapshot, input: input)' in section_load)
    check('static.no-store-modelEntries-sort', 'store.modelEntries' not in picker.replace('// No store.modelEntries getter:', '//'))
    check('static.section-complete-key', all(x in helpers for x in ['voiceRevision', 'preferences', 'existing', 'filterRevision', 'localeIdentifier']))
    check('static.section-cache-uses-extracted-helper', 'static var storage = ModelPickerSectionCache<ModelModality, [InstanceSection]>()' in picker and 'storage.read(key: key)' in picker and 'storage.write(key: key, value: value)' in picker)
    check('static.mainactor-explicit', '@MainActor\nstruct UnifiedModelPicker: View' in picker and '@MainActor\nprivate struct SessionModelPickerContent:' in session and 'nonisolated static func ==' in session)
    check('static.release-ranking-retained', 'ProviderConfigStore.sortedByReleaseRank(entries)' in picker and 'for type in ProviderType.allCases' in picker)
    check('static.locale-from-environment-and-bundle', '@Environment(\\.locale)' in picker and 'locale.identifier + "|" + AppBundle.current.bundlePath' in picker)
    check('static.projection-locale-key', 'localeIdentifier: sectionInput.localeIdentifier' in search_update)
    check('static.nil-filter-ignores-random-revision', 'config.candidateFilter == nil ? nil : config.candidateFilterRevision' in picker)
    check('static.reassigned-filter-revokes', 'didSet { candidateFilterRevision = UUID() }' in picker)
    check('static.section-cancel-and-input-fence', section_load.count('sectionInput == input') == 2 and 'refreshTask?.cancel()' in section_load)
    check('static.utility-probe-no-shared-l2', 'Task.detached(priority: .utility) { [snapshot]' in refresh and 'instance.computeHasAnyCredential()' in refresh and 'return instance.hasAnyCredential' not in refresh)
    check('static.worker-no-ui-store-capture', 'private struct CredentialProbeSnapshot: @unchecked Sendable' in picker and 'let instances: [ProviderInstance]' in picker and 'let byID = Dictionary' in refresh)
    check('static.probe-dedup', 'ModelPickerCredentialProjection.resolve(' in refresh and 'for id in ids where result[id] == nil' in helpers)
    check('static.cancel-propagates-to-worker', 'withTaskCancellationHandler' in refresh and 'onCancel: { worker.cancel() }' in refresh)
    check('static.publication-fenced', 'ModelPickerAvailabilityFence.canPublish(captured: captured' in refresh and 'current: availabilityScope(for: ids)' in refresh and 'active: scenePhase == .active' in refresh)
    check('static.epoch-snapshots', 'ProviderCredentialCache.shared.cheapCredentialStamp(for: $0)' in picker)
    check('static.auth-clears-before-reasons', refresh.index('credentialAvailability = [:]') < refresh.index('publishMemberReasons()') and 'sameIdentity(as: captured)' in refresh)
    check('static.foreground-ttl', '.task(id: scenePhase)' in picker and '15_000_000_000' in picker and 'ModelPickerAvailabilityFence.isFresh' in refresh and 'ProcessInfo.processInfo.systemUptime' in refresh)

    # [T-picker-open-suspend] The picker used to be presented over a LIVE chat:
    # a presented sheet does not unmount the view under it, so every streamed
    # chunk still re-evaluated the chat body behind the picker. With a task
    # running that put markdown/layout work on the frames the picker scrolls in.
    chat_view = CHAT_VIEW.read_text()
    sheet_block = chat_view.split('.sheet(isPresented: $showModelPicker) {', 1)[1].split('.sheet(isPresented: $showTokenUsage)', 1)[0]
    check('static.picker-sheet-suspends-streaming-ui',
          '.onChange(of: showModelPicker) { shown in' in sheet_block
          and 'vm.setStreamingUIUpdatesSuspended(shown, caller: "modelPickerSheet"' in sheet_block)
    # Resume must go through the chokepoint (flush deferred text, clear the flag,
    # republish, fire the Coordinator resume hook) rather than just flipping the
    # bool: a bare `streamingUIUpdatesSuspended = false` would drop the deferred
    # chunks and leave the snapshot stale after the sheet closes.
    suspend_body = STREAMING_UI.read_text().split('func setStreamingUIUpdatesSuspended(', 1)[1].split('func setSuspendedForTransition(', 1)[0]
    check('static.picker-sheet-resumes-through-chokepoint',
          'flushDeferredStreamingTextUpdateIfNeeded()' in suspend_body
          and 'clearStreamingUIUpdatesSuspended()' in suspend_body
          and 'objectWillChange.send()' in suspend_body)
    check('static.picker-suspend-paired-on-leave',
          'if showModelPicker {\n                vm.setStreamingUIUpdatesSuspended(false, caller: "chatDisappear"' in chat_view)
    # [T-picker-open-suspend] Suspending only the streaming TEXT writes was not
    # enough: the hidden message list kept running a layout invalidate + a
    # coalesced pin (and the contentSize KVO pin, and a sync layout inside
    # applySubViewportCompensation) on every streaming tick — the same main
    # thread the picker's List scrolls on. These four gates are what actually
    # keeps a running task off the sheet's frames; without them the residual
    # "list still stutters while a task runs" report comes straight back.
    coord = ROOT / 'src/ios/Agent/MessageList/CollectionViewMessageListV3'
    streaming_src = (coord / 'Coordinator/MessageListV3Coordinator+Streaming.swift').read_text()
    setup_src = (coord / 'Coordinator/MessageListV3Coordinator+Setup.swift').read_text()
    bindings_src = (coord / 'Coordinator/MessageListV3Coordinator+Bindings.swift').read_text()
    list_src = (coord / 'CollectionViewMessageListV3.swift').read_text()
    flush_body = streaming_src.split('func flushStreamingLayout() {', 1)[1].split('func scheduleCoalescedScroll()', 1)[0]
    check('static.picker-suspend-skips-layout-invalidate',
          flush_body.index('if vm?.streamingUIUpdatesSuspended == true {') < flush_body.index('            layout.invalidateLayout()')
          and 'pendingStreamingLayoutOnResume = true' in flush_body)
    check('static.picker-suspend-skips-coalesced-pin',
          'if self.vm?.streamingUIUpdatesSuspended == true { return }' in streaming_src.split('func scheduleCoalescedScroll() {', 1)[1])
    check('static.picker-suspend-skips-contentsize-pin',
          'guard self.vm?.streamingUIUpdatesSuspended != true else' in setup_src
          and setup_src.index('guard self.vm?.streamingUIUpdatesSuspended != true else') < setup_src.index('self.absorbPendingComposerShrink(caller: "contentSizeKVO")'))
    check('static.picker-suspend-skips-compensation-and-scroll-sink',
          'if !vm.streamingUIUpdatesSuspended {\n            coord.applySubViewportCompensation(caller: "updateUIVC")\n        }' in list_src
          and bindings_src.count('if self.vm?.streamingUIUpdatesSuspended == true { return }') >= 1)
    # The skip must be recoverable: the resume hook runs one forced flush so
    # deferred text gets its invalidate + pin, instead of landing without layout.
    check('static.picker-suspend-flushes-layout-on-resume',
          'if self.pendingStreamingLayoutOnResume {' in bindings_src
          and 'self.flushStreamingLayout()' in bindings_src.split('onStreamingUIUpdatesResumed = {', 1)[1])
    # Streaming DELTAS that bypass the text chokepoint must respect the same gate.
    sse_src = (ROOT / 'src/ios/Agent/Chat/AIChatViewModel+SSEStream.swift').read_text()
    check('static.picker-suspend-gates-thinking-and-tool-deltas',
          'guard self.streamingUIUpdatesSuspended != true else { return }' in sse_src
          and 'if shouldScroll && !uiSuspended { scrollToBottomSignal.send() }' in sse_src)
    check('static.auth-config-foreground-hooks', all(x in picker for x in ['.onChange(of: store.authRevision)', '.onChange(of: sectionInput)', '.onChange(of: scenePhase)', 'availabilityTask?.cancel()']))
    check('static.session-identity-boundary', 'ModelPickerSessionBoundary.canReuse(lhs.sessionId, rhs.sessionId)' in session and '.equatable()' in session)
    check('static.session-store-still-observed', '@ObservedObject private var store = ProviderConfigStore.shared' in session and 'store.binding(for: sid)' in session and 'store.defaultPrimaryGroupId' in session)
    check('static.session-current-closures-retained', all(x in session for x in ['currentEntryId: { [self] in currentEntryId }', 'currentGroupId: { [self] in currentGroupId }', 'if let sid = sessionId { return sid }', 'return await existingSessionId?()', 'onDraftChoice?(source)']) and 'ensureSessionId?()' not in session)
    check('static.provider-edit-contract', all(x in picker for x in ['storedInstanceIds = store.config.instances.map(\\.id)', 'storedInstanceIds: storedInstanceIds', '.sheet(item: $editingProvider)', 'ProviderInstanceDetailView(instanceId: target.id)', '!id.hasPrefix(SystemVoiceProvider.builtinProviderId + "/")']))
    check('static.collapse-and-voice-retained', all(x in picker for x in ['private func seedCollapse()', 'guard !isVoiceScenario', 'collapsedInstanceIds', 'systemTTSVoiceEntries()', 'systemVoiceRoster.revision']))
    check('static.search-debounce-cap-retained', all(x in picker for x in ['.milliseconds(120)', 'maxSearchResults = 150', '.searchable(', 'ModelSearchScorer.bestScore']))
    # Source-layout guards, not SwiftUI runtime or scrolling measurements.
    # Only the main model row loses adaptive candidates; group rows are separate.
    row = extract(PICKER, '    private func entryRow(',
        '    /// Quota hint + the subtitle', 'integration-main-model-row', False)
    tags = extract(PICKER, '    private func entryRowTags(',
        '    // MARK: - Empty State', 'integration-main-model-tags', False)
    def row_layout_contract(row_source, tag_source):
        # Match the modifiers on the subtitle itself, not another Text in the row.
        code = re.sub(r'//[^\n]*', '', row_source)
        tag_code = re.sub(r'//[^\n]*', '', tag_source)
        return {
            'no-viewthatfits': not re.search(r'\bViewThatFits\s*(?:\(|\{)', code),
            'single-line-subtitle': bool(re.search(
                r'entryRowSubtitle\(entry,\s*traits:\s*traits\)\s*'
                r'\.lineLimit\(1\)\s*\.truncationMode\(\.tail\)', code)),
            'keeps-modality-tags': 'modalityBadges(entry.model)' in code and bool(re.search(
                r'if\s+!badges\.isEmpty\s*\|\|\s*disabled\s*\{\s*'
                r'entryRowTags\(badges,\s*disabled:\s*disabled\)\s*'
                r'\.lineLimit\(1\)\s*\}', code)),
            'disabled-tag-retained': bool(re.search(
                r'if\s+disabled\s*\{\s*Text\("unavailable"', tag_code)),
        }
    contract = row_layout_contract(row, tags)
    for name, passed in contract.items():
        check('static.model-row-' + name, passed)
    # Negative controls alter real source slices in memory only. These are
    # source-contract checks, NOT compiled/runtime Swift mutant kills.
    row_controls = [
        ('adaptive-layout', 'no-viewthatfits',
         'ViewThatFits(in: .horizontal) { EmptyView() }\n' + row, tags),
        ('multiline-subtitle', 'single-line-subtitle',
         re.sub(r'(entryRowSubtitle\(entry, traits: traits\)\s*)\.lineLimit\(1\)', r'\1', row, count=1), tags),
        ('hidden-tags', 'keeps-modality-tags',
         row.replace('if !badges.isEmpty || disabled {', 'if false && (!badges.isEmpty || disabled) {', 1), tags),
        ('empty-badge-disabled', 'keeps-modality-tags',
         row.replace('if !badges.isEmpty || disabled {', 'if !badges.isEmpty {', 1), tags),
        ('missing-disabled-text', 'disabled-tag-retained', row,
         tags.replace('if disabled {', 'if false {', 1)),
    ]
    check('static.model-row-source-negative-controls',
          all((mut_row != row or mut_tags != tags)
              and not row_layout_contract(mut_row, mut_tags)[key]
              for _, key, mut_row, mut_tags in row_controls))
    check('static.balance-latency-leaves-retained', all(x in picker for x in ['QuotaSectionHeaderBadge', 'ModelQuotaMemberPill', 'ModelQuotaHintView', 'QuotaDetailSheet', 'ModelLatencyEntryState', 'InstanceSpeedTestButton', 'groupMemberRows', 'showGroupsManager', 'quickTestButton']))
    # Reviewed original sources only; never execute real quota/credential I/O.
    check('static.balance-watch-lifecycle-retained', all(x in quota for x in ['.quotaWatch(instanceId: instanceId, reason: "pickerAppeared")', '.quotaWatch(instanceId: instanceId, reason: "groupMemberAppeared")', 'content.task(id: instanceId)', 'quota.beginWatching(instanceId:', 'quota.endWatching(instanceId:']))
    check('static.balance-ttl-live-refresh-retained', all(x in coordinator for x in ['private let successTTL: TimeInterval = 30', 'addingTimeInterval(successTTL)', 'balance.validBefore.map { min($0, ttl) } ?? ttl']) and 'NativeBalanceRefreshCoordinator.shared.refreshIfDue(instanceId: instanceId, reason: reason)' in quota_store)
    check('static.config-epoch-synchronous-observer', store_property.count('configEpoch &+= 1') == 1 and store_property.index('configEpoch &+= 1') < store_property.index('entryIndex = nil') and store.count('configEpoch &+= 1') == 1)
    check('static.config-epoch-lightweight', 'config != oldValue' not in store_property and 'config == oldValue' not in store_property and 'UUID' not in store_epoch and 'UInt = 0' in store_epoch)
    check('static.save-semantics-preserved', 'guard loadDegradation == .none else' in store_save and store_save.index('guard loadDegradation') < store_save.index('configRevision &+= 1') and 'configEpoch' not in store_save and 'await Self.emitV3MarkDirty(prior: prior, current: snapshot)' in store_save)
    check('static.sync-real-assignment-no-save', 'config = deduped' in store_sync and not re.search(r'^\s*save\(\)', store_sync, re.M) and store_sync.index('if deduped == config') < store_sync.index('config = deduped') and store_sync.index('if shouldDeferSyncApply()') < store_sync.index('config = deduped'))
    check('static.init-seed-no-synthetic-epoch', 'self.config = Self.load(from: fileURL)' in store_init and 'configEpoch' not in store_init and 'self.config = loaded.config' in store)
    check('static.same-epoch-sections-and-probes', 'SectionInput(revision: store.configEpoch' in picker and 'revision: store.configEpoch, authRevision:' in refresh and 'store.configRevision' not in picker)
    check('static.shared-cache-singleton-store', '@ObservedObject private var store = ProviderConfigStore.shared' in picker and 'static var storage = ModelPickerSectionCache' in picker)
    check('static.config-change-rebuilds-group-and-search', '.onChange(of: sectionInput) { _ in\n            loadSections()\n            refreshMemberAvailability()' in picker and 'sectionsGeneration &+= 1\n        updateSearchProjection()' in section_load and 'visibleGroups = buildVisibleGroups()' in search_update)
    check('static.late-probe-reads-live-epoch', 'current: availabilityScope(for: ids)' in refresh and 'revision: store.configEpoch' in refresh)
    def assemble(helper_source=helpers, config_source=store_harness):
        return ('import Foundation\n' + helper_source + '\n' + scorer_fragment + '\n'
            + config_source + '\n' + group_harness + '\n' + fixture)
    generated = assemble()
    (out / 'baseline.swift').write_text(generated)
    manifest = {'schema': 1, 'offset_unit': 'UTF-8 bytes, zero-based half-open',
        'fragments': fragments, 'fixture': {'source': str(FIXTURE.relative_to(ROOT)), 'sha256': sha(FIXTURE.read_bytes())},
        'generated_sha256': sha(generated.encode()), 'note': 'Only baseline_input=true fragments enter baseline. This flag does not claim compilation. Integration fragments are static evidence, not simulated UI.'}
    (out / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    compiler = shutil.which('swiftc')
    result = {'static': checks, 'compiler': compiler, 'runtime_assertions': 0,
        'runtime_passes': 0, 'runtime_failures': 0, 'mutant_kills': 0,
        'mutants': [], 'runtime_status': 'not-run'}
    errors = sum(not c['passed'] for c in checks)
    def run_process(cmd, name, timeout):
        try:
            p = subprocess.run(cmd, text=True, capture_output=True, timeout=timeout)
            (out / (name + '.stdout')).write_text(p.stdout)
            (out / (name + '.stderr')).write_text(p.stderr)
            return p.returncode, p.stdout
        except subprocess.TimeoutExpired as e:
            (out / (name + '.stderr')).write_text('TIMEOUT\n' + str(e))
            return None, ''
    if args.require_swift and not compiler:
        errors += 1
        print('FAIL swift.required-compiler-unavailable')
    if args.static_only:
        result['runtime_status'] = 'SKIP --static-only'
    elif not compiler:
        result['runtime_status'] = 'SKIP swiftc unavailable'
    elif errors:
        result['runtime_status'] = 'SKIP static baseline failed'
    else:
        code, _ = run_process([compiler, '-swift-version', '5', str(out / 'baseline.swift'), '-o', str(out / 'baseline')], 'baseline-compile', 120)
        result['baseline_compile_exit'] = code
        if code != 0:
            errors += 1
            result['runtime_status'] = 'FAIL baseline compile/timeout (not a runtime failure)'
        else:
            code, text = run_process([str(out / 'baseline')], 'baseline-run', 30)
            passes = re.findall(r'^PASS (.+)$', text, re.M)
            failures = re.findall(r'^FAIL (.+)$', text, re.M)
            expected = re.findall(r'check\("([^"]+)"', fixture)
            result.update(runtime_assertions=len(passes) + len(failures),
                runtime_passes=len(passes), runtime_failures=len(failures), baseline_exit=code)
            baseline_ok = code == 0 and not failures and set(passes) == set(expected) and 'RESULT failures=0' in text
            result['runtime_status'] = 'PASS' if baseline_ok else 'FAIL baseline execution/assertion coverage'
            if not baseline_ok:
                errors += 1
            else:
                mutations = [
                    ('section-cache-disabled', 'return byKey[key]', 'return nil', 'sections.stream-500-build-once'),
                    ('cache-stuck', 'guard self.key != key else { return false }', 'guard self.key == nil else { return false }', 'cache.query-invalidates'),
                    ('probe-no-dedup', 'for id in ids where result[id] == nil', 'for id in ids', 'credential.deduplicated'),
                    ('publish-without-identity', '!cancelled && active && captured == current', '!cancelled && active', 'fence.stale-generation'),
                    ('ttl-inclusive', 'now - publishedAt < ttl', 'now - publishedAt <= ttl', 'ttl.exact-expiry'),
                    ('session-reuse-nil', 'lhs != nil && lhs == rhs', 'lhs == rhs', 'session.nil-callback-refresh'),
                    ('config-epoch-stuck', 'configEpoch &+= 1', '// missing config epoch advance', 'replacement.without-save-synchronous-epoch'),
                    ('probe-ignores-config-epoch', '!cancelled && active && captured == current', '!cancelled && active && captured.generation == current.generation && captured.authRevision == current.authRevision && captured.credentialStamps == current.credentialStamps', 'replacement.old-probe-before-successor-rejected'),
                ]
                for name, old, new, target in mutations:
                    m = {'name': name, 'target_assertion': target, 'killed': False}
                    result['mutants'].append(m)
                    mutation_source = store_harness if name == 'config-epoch-stuck' else helpers
                    if mutation_source.count(old) != 1:
                        m['status'] = 'invalid unique mutation needle'; errors += 1; continue
                    # Mutate only exact production code, never fixture tests.
                    changed = mutation_source.replace(old, new, 1)
                    mutated = (assemble(config_source=changed) if name == 'config-epoch-stuck'
                        else assemble(helper_source=changed))
                    source, binary = out / (name + '.swift'), out / name
                    source.write_text(mutated)
                    m['fragment_sha256'] = sha(changed.encode())
                    code, _ = run_process([compiler, '-swift-version', '5', str(source), '-o', str(binary)], name + '-compile', 120)
                    m['compile_exit'] = code
                    if code != 0:
                        m['status'] = 'compile-failure-or-timeout; NOT a kill'; errors += 1; continue
                    code, text = run_process([str(binary)], name + '-run', 30)
                    m['run_exit'] = code
                    m['killed'] = code == 1 and ('FAIL ' + target) in text.splitlines() and 'RESULT failures=' in text
                    m['status'] = 'target assertion killed' if m['killed'] else 'survived/crash/timeout/wrong assertion; NOT a kill'
                    if m['killed']: result['mutant_kills'] += 1
                    else: errors += 1
    result['failures'] = errors
    result['evidence_boundary'] = 'Offline helper/value-model integration only; config observer/init/sync assignment/group projection extracted verbatim with fixture Published/models/inert gates. No full ProviderConfigStore/SwiftUI runtime, Keychain, provider API, balance timing, or app compiler evidence.'
    (out / 'report.json').write_text(json.dumps(result, indent=2) + '\n')
    summary = (f"Static: {sum(c['passed'] for c in checks)}/{len(checks)}\n"
        f"Swift: {result['runtime_status']}\nRuntime assertions: {result['runtime_assertions']}\n"
        f"Mutant kills: {result['mutant_kills']}/8\nFailures: {errors}\n"
        + result['evidence_boundary'] + '\n')
    (out / 'summary.txt').write_text(summary)
    print(summary)
    return 1 if errors else 0

if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, OSError, IndexError) as error:
        print('FAIL extraction/static contract:', error, file=sys.stderr)
        sys.exit(1)
