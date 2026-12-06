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

def swift_code(source):
    # Keep strings intact but ignore comments, so commented-out legacy code
    # neither satisfies live UI assertions nor causes false regressions.
    return re.sub(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/',
                  lambda match: match[0] if match[0].startswith('"') else '', source)

def content_entries(source):
    """Find root SwiftUI expressions; modifiers/closures stay on their row."""
    depth = 0
    entries = []
    for line in swift_code(source).splitlines():
        code = re.sub(r'"(?:\\.|[^"\\])*"', '""', line).strip()
        if depth == 0 and code and not code.startswith(('.', '}')):
            entries.append(re.match(r'\w+', code)[0])
        depth += sum(code.count(c) for c in '{([') - sum(code.count(c) for c in '})]')
        if depth < 0:
            raise AssertionError('unbalanced SwiftUI content')
    check(depth == 0, 'three-row content has balanced closures')
    return entries

ui = swift_code(ui)

snapshot = between(cache, 'func account(', 'func discard(')
check('load(' not in snapshot and 'Task {' not in snapshot and 'Keychain' not in snapshot,
      'cache sync snapshot never loads credentials or schedules work')
check('current == entry.descriptor' in snapshot and 'gate.isCurrent(entry.resolution.stamp)' in snapshot,
      'sync snapshot validates current provider/region/enabled and revocation epoch')
check('credentialVersion: entry.resolution.stamp.generation' in snapshot and 'credentialVersion: UUID?' in engine,
      'request equality also fences same-UID credential replacement')
check('WorkBuddyCheckInEngine(account:' in store and 'self?.currentAccount($0)' in store and 'Self.account(' not in store,
      'production engine is wired to credential-free account cache with config epoch')
current_account = between(store, 'private func currentAccount(', 'private static func descriptor(')
check('guard var account = accounts.account(id)' in current_account
      and 'account.configurationVersion = NativeBalanceConfigurationGate.generation(id)' in current_account
      and 'return account' in current_account
      and not any(token in swift_code(current_account) for token in ['ProviderKeychainHelper', 'await ', 'Task {']),
      'account wrapper preserves native cache snapshot and synchronously captures ABA config generation')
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
identity_checks = [match.start() for match in re.finditer(
    re.escape('guard currentAccount(acc.id) == acc'), request)]
resolutions = [match.start() for match in re.finditer(
    re.escape('await accounts.resolve(acc.id, force: true)'), request)]
token_at = request.index('validAccessToken(')
send_at = request.index('session.data(for: request)')
check(len(identity_checks) == 3 and identity_checks[0] < token_at
      and token_at < identity_checks[1] < send_at < identity_checks[2],
      'live memory identity checked before token retrieval, before transmission and after response')
check(len(resolutions) == 2 and token_at < resolutions[0] < identity_checks[1] < send_at
      and send_at < resolutions[1] < identity_checks[2]
      and 'if !force, account(id)' in cache and 'if !force, flight.descriptor' in cache,
      'pre-send and post-response identity checks bypass UI TTL and older shared snapshots')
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
check(content_entries(rows.removeprefix('Section {')) == ['HStack', 'Button', 'Toggle'],
      'exactly three unconditional content entries: remaining, daily, automatic')
check(re.findall(r'(?:Text|Toggle)\("([^"\\]+)"', rows)
      == ['Remaining credits', 'Daily check-in', 'Automatic daily check-in']
      and rows.count('Text(') == 4 and rows.count('Button {') == 1 and rows.count('Toggle(') == 1,
      'three permanent labels in order; only one amount and one daily-status value')
check('Self.amount(record?.balance)' in rows
      and 'Self.checkInStatus(record, checkedToday: checkedToday, international: international)' in rows,
      'single remaining value and separate server-confirmed regional daily status')
check(not any(term in rows for term in [
    'creditRow(', 'creditValues(', 'Plan credits', 'Extra credits', 'General credits', 'Work credits',
    'Total credits (all sources)', 'Used %@ / %@', 'Base + plan bonus', 'Purchased + platform rewards',
    'record?.credits', 'record?.credit', 'record?.streak', 'trialClaimed', 'one-time trial',
    'reward(', 'streak(', "Today's reward", 'Check-in streak', 'Reward not reported',
    'Runs on foreground entry', 'Resets at China time midnight']),
      'content contains only three functions, never category/reward/streak/trial/explanatory rows')
check(not any(term in ui for term in [
    'creditRow(', 'creditValues(', 'Plan credits', 'Extra credits', 'General credits', 'Work credits',
    'Total credits (all sources)', 'Used %@ / %@', 'Base + plan bonus', 'Purchased + platform rewards',
    'Plan and extra', 'Claim one-time trial', 'Trial already claimed', 'trialClaimed']),
      'deleted category/total/used detail and trial entry remain absent throughout WB UI')
row_heights = re.findall(r'\.frame\(minHeight:\s*(\d+)\)', ui)
check(len(row_heights) == 3 and set(row_heights) == {'36'}
      and len(re.findall(r'\.frame\(minHeight:\s*36\)', rows)) == 3,
      'each of exactly three live content rows has 36-point minimum height')
check(not re.search(r'\.frame\([^)]*\bheight\s*:', rows)
      and not re.search(r'private func \w+\([^{}]*-> some View', ui),
      'no fixed content-height clipping or hidden category-row view helper')
header = between(ui, '} header:', '} footer:')
check('Text("Credits")' in header and 'arrow.clockwise' in header and 'ZStack' in header
      and 'ProgressView()' in header and '.frame(width: 24, height: 24)' in header
      and 'intent: .status' in header,
      'header refresh/spinner retain one constant slot and read-only refresh')
footer = between(ui, '} footer:', '.task(id: record?.confirmedUntil)')
check(re.search(r'if let message = Self\.status\(', footer) is not None
      and 'Text(message)' in footer and 'reservesSpace:' not in footer,
      'footer preserves optional whitelisted error/auth status alongside permanent explanations')
international_footer, domestic_footer = footer.split('} else {', 1)
domestic_footer = domestic_footer[:domestic_footer.index('if let message = Self.status(')]
check('if international {' in international_footer
      and 'Text("WorkBuddy AI offers a one-time trial, not daily check-in.")' in international_footer
      and not any(term in international_footer for term in ['Self.reward(', 'Self.streak('])
      and 'Text("Runs on foreground entry for this account only when enabled. Resets at China time midnight; errors can be retried manually.")' in domestic_footer
      and 'Text(Self.reward(record, checkedToday: checkedToday))' in domestic_footer
      and 'Text(Self.streak(record?.streak))' in domestic_footer,
      'footer keeps the exact complete domestic explanation/reward/streak and international-only explanation')
footer_texts = re.findall(r'\bText\([^\n]*(?:\n\s*\.[^\n]+)*', footer)
check(bool(footer_texts) and all(re.search(r'\.fixedSize\(horizontal:\s*false,\s*vertical:\s*true\)', text)
                               for text in footer_texts)
      and not re.search(r'\.(?:lineLimit|truncationMode|clipped|clipShape|mask|minimumScaleFactor)\b', footer)
      and not re.search(r'\.frame\([^)]*\b(?:height|minHeight|maxHeight)\s*:', footer),
      'every explanation/reward/streak/status Text expands vertically without truncation or fixed footer height')
check(not re.search(r'\b(?:Button|Toggle|Link|NavigationLink)\b', footer)
      and not any(term in footer for term in ['store.run(', 'setAutomatic(', 'Plan and extra',
                                             'Plan credits', 'Extra credits', 'Total credits (all sources)']),
      'footer is explanatory only: no trial/mutation/navigation entry or restored deleted-detail prose')
reward = between(ui, 'private static func reward(', 'private static func streak(')
streak = between(ui, 'private static func streak(', 'private static func checkInStatus(')
check(re.search(r'if checkedToday\s*\{\s*guard let credit = record\?\.credit, credit\.isFinite, credit >= 0 else\s*\{\s*return String\(localized: "Reward not reported by server"\)\s*\}\s*return String\(format: String\(localized: "Today\'s reward: \+%@ credits"\), amount\(credit\)\)\s*\}\s*return String\(localized: "Today\'s reward: —"\)', reward)
      and reward.count('record?.credit') == 1,
      'reward uses only finite nonnegative server credit inside checkedToday; missing/expired values stay honest')
check('guard let value, value >= 0 else { return String(localized: "Check-in streak: —") }' in streak
      and 'return String(format: String(localized: "Check-in streak: %lld days"), Int64(value))' in streak,
      'streak displays only nonnegative server streak, otherwise dash')
check(not re.search(r'\b(?:100|33)(?:\.0+)?\b', reward + streak)
      and not any(term in reward + streak for term in ['.balance', '.credits', '?? 0', 'checkedIn', 'Calendar', 'Date(']),
      'reward/streak have no hardcoded awards, fake zero, balance substitution or locally invented streak')
status = between(ui, 'private static func status(', 'private static func message(')
check(re.search(r'\)\s*->\s*String\?', status) is not None
      and re.search(r'return nil\s*\}\s*$', status)
      and not re.search(r'return\s+"\s*"', status),
      'healthy WB status ends with nil, not a space or success explanation')
check(not re.search(r'\b(?:URLSession|URLRequest|ProviderKeychainHelper|Keychain|Timer|BGTaskScheduler)\b', ui)
      and ui.count('store.run(instance.id, intent: .manual)') == 1
      and ui.count('store.run(instance.id, intent: .status)') == 2,
      'UI has only existing manual/header/initial Store actions, no new network, credential or scheduling entry')
check('guard let value, value.isFinite, value >= 0 else { return "—" }' in ui,
      'UI formats unknown/nonfinite/negative as dash, never fake zero')
check('guard !international else { return }' in rows
      and re.search(r'get:\s*\{\s*!international\s*&&', rows)
      and re.search(r'set:\s*\{\s*guard !international else \{ return \}', rows)
      and len(re.findall(r'\.disabled\([^)]*\binternational\b', rows)) == 2,
      'international daily and auto stay visible but disabled; false binding and manual/setter guards')
check('intent == .manual && records[id]?.trialClaimed != true' in engine,
      'existing isolated trial engine behavior unchanged; UI does not relabel it as daily')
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
keys = set(re.findall(r'(?:Text|Toggle|Label)\("([^"\\]+)"', ui))
keys.update(re.findall(r'String\(localized: "([^"\\]+)"', ui))
check({'Remaining credits', 'Daily check-in', 'Automatic daily check-in'} <= keys,
      'all required labels come from actual UI literals, not retired localization keys')
for key in sorted(keys):
    translations = localized.get(key, {}).get('localizations', {})
    check(all(translations.get(lang, {}).get('stringUnit', {}).get('value', '').strip()
              for lang in ['en','zh-Hans','zh-Hant']),
          'nonempty localized EN/CN/TW live label/status: ' + key)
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
