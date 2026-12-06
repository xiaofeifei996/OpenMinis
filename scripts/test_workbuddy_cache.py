#!/usr/bin/env python3
"""Offline structural contracts + real production Swift cache/credits fixtures.
No credential access, network or live API. Missing swiftc is always explicit SKIP.
"""
from pathlib import Path
import json, re, shutil, subprocess, sys, tempfile
ROOT = Path(__file__).resolve().parents[1]
WB = ROOT / 'src/ios/Providers/WorkBuddy'
cache = (WB / 'WorkBuddyCheckInAccountCache.swift').read_text()
store = (WB / 'WorkBuddyCheckInStore.swift').read_text()
engine = (WB / 'WorkBuddyCheckInEngine.swift').read_text()
ui = (WB / 'WorkBuddyCheckInSection.swift').read_text()
gate = (WB / 'WorkBuddyOAuthCredentialGate.swift').read_text()
manager = (WB / 'WorkBuddyChinaOAuthManager.swift').read_text()
credits = (WB / 'WorkBuddyCreditSummary.swift').read_text()
project = (ROOT / 'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
detail = (ROOT / 'src/ios/Views/Providers/ProviderInstanceDetailView.swift').read_text()
fixture = (ROOT / 'scripts/workbuddy-cache-tests/main.swift').read_text()
checks = 0
def check(condition, message):
    global checks
    if not condition: raise AssertionError(message)
    checks += 1
    print('PASS cache/UI static:', message)
def between(source, start, end):
    return source[source.index(start):source.index(end, source.index(start))]

snapshot = between(cache, 'func account(', 'func discard(')
check('load(' not in snapshot and 'Task {' not in snapshot and 'Keychain' not in snapshot,
      'cache sync snapshot never loads credentials or schedules work')
check('current == entry.descriptor' in snapshot and 'gate.isCurrent(entry.resolution.stamp)' in snapshot,
      'sync snapshot validates current provider/region/enabled and revocation epoch')
check('credentialVersion: entry.resolution.stamp.generation' in snapshot and 'credentialVersion: UUID?' in engine,
      'request equality also fences same-UID credential replacement')
check('WorkBuddyCheckInEngine(account:' in store and 'self?.accounts.account($0)' in store and 'Self.account(' not in store,
      'production engine is actually wired to credential-free account cache')
check('accounts.account(id)?.authenticated' in store and 'func resolved(' in store,
      'UI auth/loading getters are memory-only')
check('ProviderKeychainHelper' not in ui and 'Keychain' not in engine and 'engine.run(' not in ui,
      'body/engine snapshots do not touch Keychain; actions use async Store facade')
descriptor = between(store, 'private static func descriptor(', 'private func prepare(')
check('ProviderKeychainHelper' not in descriptor and 'loadOAuth' not in descriptor,
      'descriptor getter reads configuration only')
check(store.index('Task.detached(') < store.index('ProviderKeychainHelper.loadOAuthString'),
      'all Store secret reads live in a detached worker')
check('provider.rawValue + ":" + domain + ":" + (uid.isEmpty ? token : uid)' in store,
      'digest remains byte-compatible with pre-cache persisted account identity')
check('String' not in between(cache, 'struct Resolution:', 'private struct Entry').replace('let identity: String', ''),
      'resolution contains only digest/stamp/auth flag, not token text')
check('self.flights[id]?.id == flightId' in cache and 'value.stamp == stamp' in cache and '!Task.isCancelled' in cache,
      'canceled/old resolver cannot publish or delete replacement flight')
check('flight.descriptor == current, gate.isCurrent(flight.stamp)' in cache,
      'new generation/descriptor does not join stale resolver')
check(cache.index('self.entries[id] = Entry') < cache.index('await task.value'),
      'publication is within shared task before coalesced waiters resume')
short_check = between(gate, 'func isCurrent(', '/// Invalidate')
check('generationLock.lock()' in short_check and '\n        lock.lock()' not in short_check,
      'body generation checks never wait for Keychain I/O lock')
check('generationLock.unlock()\n        let previous' in gate,
      'short generation lock is released before persistence or callbacks')
check('Task.detached(priority: .userInitiated)' in manager and '@Sendable (String) -> [String: String]' in manager,
      'OAuth per-request snapshot no longer synchronously reads credentials on UI actor')
check('return gate.commit(stamp, write:' in manager and 'guard read(instanceId) == credentials' in manager,
      'background refresh retains indivisible snapshot comparison + rotated writes')
request = between(store, 'private func request(', '\n}\n\n/// Never forward')
check(request.count('guard accounts.account(acc.id) == acc') == 2
      and request.rindex('guard accounts.account(acc.id) == acc') > request.index('validAccessToken(')
      and request.rindex('guard accounts.account(acc.id) == acc') < request.index('session.data(for: request)'),
      'live memory epoch/identity checked before token retrieval and before transmission')
check(request.index('await accounts.resolve(acc.id, force: true)') > request.index('validAccessToken(')
      and request.index('await accounts.resolve(acc.id, force: true)') < request.rindex('guard accounts.account(acc.id) == acc')
      and 'if !force, account(id)' in cache and 'if !force, flight.descriptor' in cache,
      'pre-send background identity check bypasses UI TTL and any older shared snapshot')
check('accounts.discard(instanceId)' in store and 'engine.reset(instanceId)' in store,
      'explicit replacement clears resolved identity and engine state')
check('await restoration?.value' in store and 'await accounts.resolve(id)' in store,
      'async facade waits for persisted flags and resolved identity')
check('guard let acc = account(id) else { cancel(id); continue }' in engine,
      'unresolved identity does not erase persisted opt-in during reconciliation')
check('!touched.contains(id)' in engine and 'touched.insert(id)' in engine,
      'late disk restore cannot resurrect reset/deleted account')
check('actor WorkBuddyCheckInPersistence' in cache and 'guard revision > self.revision' in cache,
      'disk coding/writes are off UI actor with stale-write revision guard')
check('engine.records != persisted' in store and 'JSONEncoder' not in store and 'UserDefaults' not in store,
      'busy notifications do not encode or rewrite unchanged records on UI actor')
rows = between(ui, 'Section {', '} header:')
check(rows.index('creditRow("Plan credits"') < rows.index('creditRow("Extra credits"') < rows.index('Text("Remaining credits")') < rows.index('Button {') < rows.index('Toggle('),
      'credits card keeps plan/extra/remaining/action/automatic order')
check('if let' not in rows and 'if checkedToday &&' not in rows and 'if engine.busy' not in rows,
      'loading/results do not insert or remove credit/action rows')
check('Base + plan bonus' not in ui and 'Purchased + platform rewards' not in ui
      and 'Text(detail)' not in ui and 'detail: LocalizedStringKey' not in ui,
      'plan/extra rows have no category-explanation subtitles')
row_heights = re.findall(r'\.frame\(minHeight:\s*(\d+)\)', ui)
check(len(row_heights) == 4 and set(row_heights) == {'36'},
      'plan/extra/remaining/check-in/automatic share the 36-point minimum content height')
credit_row = between(ui, 'private func creditRow(', 'private static func amount(')
check('VStack' not in credit_row and 'Text(title).lineLimit(1)' in credit_row
      and '.frame(height:' not in ui,
      'single-line credit titles align with balance; larger text can grow without a fixed height')
header = between(ui, '} header:', '} footer:')
check('Text("Credits")' in header and 'arrow.clockwise' in header and 'ZStack' in header and '.frame(width: 24, height: 24)' in header,
      'title-right refresh/spinner occupy one constant slot')
check('lineLimit(2, reservesSpace: true)' in ui and 'lineLimit(1, reservesSpace: true)' in ui,
      'footer reserves reward/streak/status lines during loading and errors')
check('guard let value, value.isFinite, value >= 0 else { return "—" }' in ui,
      'UI formats unknown/nonfinite/negative as dash, never fake zero')
check('if !international' in rows and 'one-time trial, not daily check-in' in ui
      and 'intent == .manual && records[id]?.trialClaimed != true' in engine,
      'international one-time manual trial remains distinct from China daily automation')
check(re.search(r'if WorkBuddyCheckInStore.supports\(instance\)\s*\{\s*WorkBuddyCheckInSection\(instance: instance\)\s*\}\s*(?:else if TraeCheckInStore.supports\(instance\)\s*\{\s*TraeCheckInSection\(instance: instance\)\s*\}\s*)?else\s*\{\s*ProviderQuotaSection', detail) is not None,
      'dedicated credits replaces generic quota rather than duplicating it (optional adjacent TRAE card)')
for field in ['CreditGroups', 'Kind', 'TotalCredits', 'CycleTotalCapacity', 'CycleUsedCapacity', 'CycleRemainCapacity']:
    check('"' + field + '"' in credits, 'official summary field: ' + field)
check(all('group("' + k + '")' in credits for k in ['plan_base','plan_bonus','addon','benefit']),
      '4 official category kinds are parsed explicitly')
check('Metrics.aggregate([planBase, planBonus])' in credits and 'Metrics.aggregate([addon, benefit])' in credits,
      'plan bonus is plan; extra is purchase plus platform reward only')
check('guard let planBase, let planBonus' in credits and 'guard let addon, let benefit' in credits
      and 'values.allSatisfy({ $0 != nil })' in credits and 'guard !rows.isEmpty' in credits,
      'absent category or member metric poisons aggregate instead of contributing invented zero')
check('CFBooleanGetTypeID()' in credits and '$0.isFinite && $0 >= 0' in credits and 'result.isFinite' in credits,
      'boolean/negative/nonfinite/overflow amounts rejected')
check(not re.search(r'^\s*(?:(?:var|let)\s+)?(?:remaining|used)\s*=\s*total\s*-', credits, re.M) and 'var credits: WorkBuddyCreditSummary?' in engine,
      'no derived used value and legacy cache has optional metrics')
for name in ['WorkBuddyCheckInAccountCache.swift','WorkBuddyCreditSummary.swift']:
    check(project.count('/* ' + name + ' in Sources */') == 2 and project.count('path = ' + name + ';') == 1,
          'Xcode app target registered once: ' + name)
localized = json.loads((ROOT / 'src/ios/Localizable.xcstrings').read_text())['strings']
keys = set(re.findall(r'String\(localized: "([^"\\]+)"', ui))
keys.update(['Credits','Plan credits','Extra credits','Remaining credits','Base + plan bonus','Purchased + platform rewards'])
check(all(k in localized and all(lang in localized[k]['localizations'] for lang in ['en','zh-Hans','zh-Hant']) for k in keys),
      'all new card labels/footer/errors localized EN/CN/TW')
check(fixture.count('try await test(') >= 20 and 'URLSession' not in fixture and 'ProviderKeychainHelper' not in fixture,
      '20+ real-production cache/credits fixtures need no credentials or sockets')
print(f'PASS {checks} cache/UI static contracts')
compiler = shutil.which('swiftc')
if not compiler:
    print('SKIP cache/credits Swift runtime: swiftc unavailable; production fixtures NOT compiled or executed')
    sys.exit(1 if '--require-swift' in sys.argv else 0)
with tempfile.TemporaryDirectory(prefix='workbuddy-cache-') as tmp:
    binary = Path(tmp) / 'cache-tests'
    sources = ['WorkBuddyRegion.swift','WorkBuddyCreditSummary.swift','WorkBuddyCheckInEngine.swift',
               'WorkBuddyOAuthCredentialGate.swift','WorkBuddyCheckInAccountCache.swift']
    subprocess.run([compiler, '-swift-version', '5', '-parse-as-library',
                    *[str(WB / name) for name in sources], str(ROOT / 'scripts/workbuddy-cache-tests/main.swift'),
                    '-o', str(binary)], check=True, timeout=180)
    subprocess.run([str(binary)], check=True, timeout=90)
