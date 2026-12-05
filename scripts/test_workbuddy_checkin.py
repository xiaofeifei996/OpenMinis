#!/usr/bin/env python3
"""Offline contracts plus real production Swift fixtures when swiftc exists.
No network, Keychain or live billing calls. Missing compiler is an explicit SKIP,
never reported as a passing Swift runtime test. --require-swift makes it fatal.
"""
from pathlib import Path
import json, re, shutil, subprocess, sys, tempfile
ROOT = Path(__file__).resolve().parents[1]
WB = ROOT / 'src/ios/Providers/WorkBuddy'
engine = (WB / 'WorkBuddyCheckInEngine.swift').read_text()
store = (WB / 'WorkBuddyCheckInStore.swift').read_text()
credits = (WB / 'WorkBuddyCreditSummary.swift').read_text()
ui = (WB / 'WorkBuddyCheckInSection.swift').read_text()
app = (ROOT / 'src/ios/MinisApp.swift').read_text()
config = (ROOT / 'src/ios/Providers/ProviderConfigStore.swift').read_text()
manager = (WB / 'WorkBuddyChinaOAuthManager.swift').read_text()
project = (ROOT / 'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
fixtures = (ROOT / 'scripts/workbuddy-checkin-tests/main.swift').read_text()
checks = 0
def check(condition, message):
    global checks
    if not condition: raise AssertionError(message)
    checks += 1
    print('PASS static:', message)

check('URLSession' not in engine and 'Keychain' not in engine, 'fixtures compile the real injected Foundation engine')
check('www.codebuddy.cn' in store and 'www.workbuddy.ai' in store, 'billing uses official fixed regional hosts')
for header in ['Authorization', 'x-codebuddy-request', 'User-Agent', 'Accept-Language', 'Content-Type']:
    check(header in store, 'existing client header: ' + header)
check('validAccessToken(instanceId: acc.id)' in store, 'existing OAuth refresh manager is reused')
check('preservesWorkBuddyCheckIn: true' in manager and '&& !preservesWorkBuddyCheckIn' in config, 'token rotation explicitly distinguished from account replacement')
check('credentialsReplaced(instanceId: instanceId)' in config and 'func reset(' in engine, 'credential replacement/deletion reset cached day and opt-in')
check('WorkBuddyBillingRedirectBlocker' in store and 'completionHandler(nil)' in store, 'billing redirects cannot forward bearer credentials')
check('didReceive challenge' not in store and 'serverTrust' not in store and 'CERT_NONE' not in store, 'default TLS trust remains enabled')
check('automatic = false' in engine and 'acc.region == .china' in engine, 'auto defaults off and domestic only')
check('flights[id]' in engine and 'generation' in engine and 'withTaskCancellationHandler' in engine, 'singleflight and cancellation generation guards present')
check('Asia/Shanghai' in engine and 'reply.serverDate ?? now()' in engine, 'server clock/reset preferred with Shanghai fallback')
check('15 * 60' in engine and 'retryAfter' in engine, 'automatic failure backoff is bounded')
check(engine.index('try await status(acc, intent, generation)') < engine.index('"/billing/meter/daily-checkin"'), 'server status queried before mutation')
check('guard checkedToday(id) else { throw Failure.unconfirmed }' in engine, 'POST response cannot fabricate confirmed day')
check('code == 14051' in engine and 'intent == .manual && records[id]?.trialClaimed != true' in engine, 'international trial is explicit/manual/one-time')
check('case authentication, network, server, invalidResponse, unconfirmed' in engine and 'localizedDescription' not in engine + store + ui, 'only safe whitelisted errors reach UI/cache')
check('ProviderConfigStore.shared.instances.filter' in store and 'activeProvider' not in store, 'foreground scheduler visits every opted-in instance')
check('withTaskGroup' in store and 'Task { await WorkBuddyCheckInStore.shared.onActive() }' in app, 'foreground billing is nonblocking and independent')
check('WorkBuddyCheckInSection(instance: instance)' in (ROOT / 'src/ios/Views/Providers/ProviderInstanceDetailView.swift').read_text(), 'native detail section is wired after quota')
check('today_credit' in engine and 'TotalCredits' in credits and 'WorkBuddyCreditSummary.parse(data)' in engine and 'Reward not reported by server' in ui, 'actual reward and refreshed balance; missing reward stays unknown')
check(not re.search(r'^\s*(for|while|repeat)\b', engine[engine.index('func run('):engine.index('private func valid(')], re.M), 'no retry/poll loop in request gate')
check('Today' not in ''.join(p.name for p in WB.glob('*CheckIn*')), 'no removed Today integration included')
for name in ['WorkBuddyCheckInEngine.swift', 'WorkBuddyCheckInStore.swift', 'WorkBuddyCheckInSection.swift']:
    check(project.count('/* ' + name + ' in Sources */') == 2 and project.count('path = ' + name + ';') == 1, 'Xcode source registered exactly once: ' + name)
localized = json.loads((ROOT / 'src/ios/Localizable.xcstrings').read_text())['strings']
keys = set(re.findall(r'(?:Text|Toggle|Label)\("([^"\\]+)"', ui))
keys.update(k for k in re.findall(r'return "([^"\\]+)"', ui) if k.strip() and k != '—')
keys.update(re.findall(r'String\(localized: "([^"\\]+)"', ui))
keys.update(['Trial already claimed','Claim one-time trial','Checked in today','Daily check-in','WorkBuddy trial','WorkBuddy check-in'])
for key in sorted(keys):
    check(key in localized and all(lang in localized[key]['localizations'] for lang in ['en','zh-Hans','zh-Hant']), 'localized EN/CN/TW: ' + key)
check(fixtures.count('try await test(') >= 20 and 'URLSession' not in fixtures, '20+ real Swift deterministic offline fixture cases')
check('.task(id: record?.confirmedUntil)' in ui and 'Task.sleep(for: .seconds(remaining))' in ui
      and 'displayDate = Date()' in ui, 'visible day expires at reset via one local cancellable sleep')
check('if checkedToday' in ui and ': checkedToday)' in ui
      and 'engine.run' not in ui[ui.index('.task(id: record?.confirmedUntil)'):ui.index('.task(id: instance.id)')],
      'reset refreshes display/button state only, without automatic action or billing request')
compiler = shutil.which('swiftc')
print(f'PASS {checks} static contracts')
# Also compiles the actual production OAuth Manager/Flow/gate/error mapper.
# Existing CI already invokes this entry point with --require-swift.
subprocess.run([sys.executable, str(ROOT / 'scripts/test_workbuddy_oauth.py'),
                *(['--require-swift'] if '--require-swift' in sys.argv else [])], check=True)
subprocess.run([sys.executable, str(ROOT / 'scripts/test_workbuddy_cache.py'),
                *(['--require-swift'] if '--require-swift' in sys.argv else [])], check=True)
if not compiler:
    print('SKIP Swift runtime: swiftc unavailable; production engine fixtures NOT executed')
    sys.exit(1 if '--require-swift' in sys.argv else 0)
with tempfile.TemporaryDirectory(prefix='workbuddy-offline-') as tmp:
    binary = Path(tmp) / 'workbuddy-checkin-tests'
    subprocess.run([compiler, '-swift-version', '5', '-parse-as-library',
                    str(WB / 'WorkBuddyRegion.swift'), str(WB / 'WorkBuddyCreditSummary.swift'),
                    str(WB / 'WorkBuddyCheckInEngine.swift'),
                    str(ROOT / 'scripts/workbuddy-checkin-tests/main.swift'), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
