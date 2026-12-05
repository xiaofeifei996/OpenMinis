#!/usr/bin/env python3
"""Offline source contracts + actual production Swift fixtures when available.
No credentials, reference script execution, live requests, CI or scheduling.
Missing swiftc is explicit SKIP; --require-swift makes it a failure.
"""
from pathlib import Path
import json, re, shutil, subprocess, sys, tempfile
ROOT = Path(__file__).resolve().parents[1]
TRAE = ROOT / 'src/ios/Providers/Trae'
source = {name: (TRAE / (name + '.swift')).read_text() for name in [
    'TraeCheckInProtocol', 'TraeCheckInEngine', 'TraeCheckInCredentialGate',
    'TraeCheckInStore', 'TraeCheckInSection']}
wire, engine, gate, store, ui = source.values()
project = (ROOT / 'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
config = (ROOT / 'src/ios/Providers/ProviderConfigStore.swift').read_text()
app = (ROOT / 'src/ios/MinisApp.swift').read_text()
view = (ROOT / 'src/ios/Views/Providers/ProviderInstanceDetailView.swift').read_text()
fixture = (ROOT / 'scripts/trae-checkin-tests/main.swift').read_text()
checks = 0

def check(value, label):
    global checks
    assert value, label
    checks += 1
    print('PASS static:', label)

check('sign.py:137-174' in wire and 'NOT an official schema' in wire, 'reference provenance and schema limitation stated')
check('https://api.trae.cn/trae/api/v2/ug/checkin_credits/' in wire, 'fixed reference endpoint host and path')
for header in ['Cloud-IDE-JWT ', 'x-app-type', 'x-device-id', 'x-user-region', 'Origin', 'Referer', 'req_source']:
    check(header in wire, 'reference mapping: ' + header)
check('site == "china"' in wire and 'credential.eligible' in wire and 'https://trae-api-cn.mchost.guru' in wire, 'strict native CN metadata gate')
check('Self.headerValue(token)' in wire and 'Self.headerValue(deviceID)' in wire, 'header injection/empty identity rejected')
check('hasManualOverride: !values[5].isEmpty' in store and 'credential.eligible && !hasManualOverride' in store, 'manual override never sent to reference endpoint')
check('instance.providerType == .trae,' in store and 'instance.credentialType == .oauth' in store and 'instance.effectiveCustomBaseURL == nil' in store, 'international/custom/non-OAuth/disabled requests blocked')
check('TraeKeychain.access, TraeKeychain.deviceID, TraeKeychain.site' in store and 'TraeKeychain.gate, TraeKeychain.apiOrigin' in store, 'existing OAuth credential tuple reused; no fabricated device ID')
check('CFGetTypeID(number) == CFBooleanGetTypeID()' in wire, 'literal Bool status, not NSNumber/string coercion')
check('guard reply.status == 200' in wire and 'guard code == 0' in wire, 'HTTP failures and nonzero codes rejected')
check('== 1001' in wire and 'contains("authenticate")' in wire and 'reply.status == 401' in wire, 'safe auth classification')
check('9095' in wire and not re.search(r'code\s*==\s*9095', wire), '9095 never special-cased as success')
check('item["code"] != nil' in wire and 'root["data"] != nil' in wire, 'envelope codes and conflicting status checked')
check('CFGetTypeID(number) != CFBooleanGetTypeID()' in wire, 'boolean code false cannot equal integer code0')
check('1_048_576' in wire, 'response parsing size capped')
check(engine.index('let first = try Wire.checkedIn') < engine.index('if first || intent == .status') < engine.index('Wire.acceptedClaim'), 'claim only after successful literal false')
check('let confirmed = try Wire.checkedIn' in engine and 'guard confirmed else { throw Wire.Failure.unconfirmed }' in engine, 'claim acknowledgment requires second true status')
check('Record(error: error as? Wire.Failure ?? .network)' in engine and 'records[id] = (acc, Record())' in engine, 'failures/unknown observations clear stale signed status')
check('URLSession' not in engine and 'Keychain' not in engine, 'fixtures execute injected production engine, not copied logic')
check('flights[id]' in engine and 'flight.account' in engine and 'account(acc.id) == acc' in engine, 'per-instance singleflight and account/generation guards')
check('withTaskCancellationHandler' in engine and 'task.cancel()' in engine, 'parent cancellation propagates')
check('configuration: String' in engine and 'String(store.configRevision)' in store, 'disable/re-enable/config cycles revoke suspended results')
check('snapshot.identity == account.identity' in store and 'fresh.identity == account.identity' in store, 'fresh secret fingerprint compared before send and after reply')
check('self.currentAccount(account.id) == account' in store, 'send child rechecks live instance before transmission')
check('Task.detached' in store and 'ProviderKeychainHelper.loadOAuthString' not in ui, 'no UI body/main-thread check-in Keychain reads')
check('URLSessionConfiguration.ephemeral' in store and 'config.urlCredentialStorage = nil' in store and 'config.httpCookieStorage = nil' in store and 'config.urlCache = nil' in store, 'ephemeral transport without cookie/credential/cache persistence')
check('completionHandler(nil)' in store and 'didReceive challenge' not in store and 'serverTrust' not in store, 'all redirects refused, default TLS trust intact')
check('generationLock' in gate and 'ioLock' in gate and 'old?.1()' in gate, 'synchronous revocation and outside-lock cancellation')
check(config.count('account.hasPrefix("trae-") || account == "manual-oauth-token"') == 2 and 'TraeCheckInCredentialGate.shared.mutate(instanceId' in config, 'shared writes and deletes fence credentials immediately')
check('WorkBuddyOAuthCredentialGate.shared.mutate(instanceId: instanceId, write: write)' in config and 'preservesWorkBuddyCheckIn' in config, 'existing WorkBuddy rotation path retained')
check('TraeCheckInSection(instance: instance)' in view and 'WorkBuddyCheckInSection(instance: instance)' in view, 'fixed dedicated card wired without replacing WB')
check('.task(id: observationKey)' in ui and 'configStore.authRevision' in ui and 'configStore.configRevision' in ui, 'visible account/config changes refresh status snapshot')
check('TraeCheckInStore.shared.suspend()' in app and '.onDisappear { store.clear(instance.id) }' in ui and '.onChange(of: scenePhase)' in ui, 'leaving foreground/detail invalidates observations and flights')
check('if scenePhase == .active' in ui and 'phase == .active' in ui, 'only visible foreground status refresh')
check('UserDefaults' not in store and 'Codable' not in engine and 'Calendar' not in engine and 'Asia/Shanghai' not in engine, 'no local-day cache or persisted credentials/status')
check('case status, manual' in engine and 'setAutomatic' not in engine and 'Toggle(' not in ui, 'manual-only scope: no unsupported automatic claims or settings')
check('credits\"]' not in wire and 'extra_credits\"]' not in wire and 'balance' not in engine, 'credits/reward meanings deliberately not inferred')
check('localizedDescription' not in store + engine + ui, 'only whitelisted error messages reach UI')
for name in source:
    check(project.count('/* ' + name + '.swift in Sources */') == 2
          and project.count('path = ' + name + '.swift;') == 1, 'exact Xcode source registration: ' + name)
    ids = re.findall(r'^\s*([A-F0-9]+) /\* ' + name + r'\.swift(?: in Sources)? \*/ =', project, re.M)
    check(len(ids) == 2 and all(len(x) == 24 for x in ids), 'valid unique PBX IDs: ' + name)
localized = json.loads((ROOT / 'src/ios/Localizable.xcstrings').read_text())['strings']
keys = set(re.findall(r'(?:Text|Toggle)\("([^"\\]+)"', ui))
keys.update(re.findall(r'String\(localized: "([^"\\]+)"', ui))
for key in sorted(keys):
    check(key in localized and all(lang in localized[key]['localizations'] for lang in ['en','zh-Hans','zh-Hant']), 'localized EN/zh-Hans/zh-Hant: ' + key)
check(fixture.count('await test(') >= 35 and 'URLSession(' not in fixture and 'ProviderKeychainHelper' not in fixture, '35+ actual production Swift offline fixture groups')
check('UIApplication.shared.applicationState == .active' in store, 'all account/send gates require current foreground state')
check('preparations[id] == preparation' in store and 'preparations.removeAll()' in store
      and 'preparations[id] = nil' in store, 'leave-detail/background/replacement revokes async preparation before any send')
print(f'PASS {checks} static source contracts (not Swift runtime execution)')
compiler = shutil.which('swiftc')
if not compiler:
    print('SKIP Swift runtime: swiftc unavailable; production fixtures NOT compiled/executed')
    sys.exit(1 if '--require-swift' in sys.argv else 0)
with tempfile.TemporaryDirectory(prefix='trae-checkin-offline-') as tmp:
    binary = Path(tmp) / 'trae-checkin-tests'
    subprocess.run([compiler, '-swift-version', '5', '-parse-as-library',
                    str(TRAE / 'TraeCheckInProtocol.swift'),
                    str(TRAE / 'TraeCheckInCredentialGate.swift'),
                    str(TRAE / 'TraeCheckInEngine.swift'),
                    str(ROOT / 'scripts/trae-checkin-tests/main.swift'),
                    '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
