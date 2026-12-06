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
adapter = (TRAE / 'TraeCheckInConfigurationGate.swift').read_text()
source['TraeCheckInConfigurationGate'] = adapter
instance = (ROOT / 'src/ios/Providers/ProviderInstance.swift').read_text()
workflow = (ROOT / '.github/workflows/workbuddy-oauth-check.yml').read_text()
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
check('configuration.eligible' in adapter and 'providerType == "trae" && credentialType == "oauth" && isEnabled && customBaseURL == nil' in adapter, 'international/custom/non-OAuth/disabled requests blocked by production config adapter')
check('TraeKeychain.access, TraeKeychain.deviceID, TraeKeychain.site' in store and 'TraeKeychain.gate, TraeKeychain.apiOrigin' in store, 'existing OAuth credential tuple reused; no fabricated device ID')
check('guard let checked = body["checked_in"] as? NSNumber' in wire and 'CFGetTypeID(checked) == CFBooleanGetTypeID()' in wire, 'literal Bool status, not NSNumber/string coercion')
check('guard reply.status == 200' in wire and 'guard code == 0' in wire, 'HTTP failures and nonzero codes rejected')
check('== 1001' in wire and 'contains("authenticate")' in wire and 'reply.status == 401' in wire, 'safe auth classification')
check('9095' in wire and not re.search(r'code\s*==\s*9095', wire), '9095 never special-cased as success')
check('item["code"] != nil' in wire and 'root["data"] != nil' in wire, 'envelope codes and conflicting status checked')
check('CFGetTypeID(number) != CFBooleanGetTypeID()' in wire, 'boolean code false cannot equal integer code0')
check('1_048_576' in wire, 'response parsing size capped')
check(engine.index('let firstStatus = try Wire.status') < engine.index('if first || statusOnly') < engine.index('Wire.acceptedClaim'), 'claim only after successful literal false')
check('let confirmation = try Wire.status' in engine and 'guard confirmation.checkedIn else { throw Wire.Failure.unconfirmed }' in engine, 'claim acknowledgment requires second true status')
check('Record(error: failure)' in engine and 'Wire.failure(error)' in engine and 'records[id] = (acc, Record())' in engine, 'failures/unknown observations clear stale signed status')
check('URLSession' not in engine and 'Keychain' not in engine, 'fixtures execute injected production engine, not copied logic')
check('flights[id]' in engine and 'flight.account' in engine and 'account(acc.id) == acc' in engine, 'per-instance singleflight and account/generation guards')
check('withTaskCancellationHandler' in engine and 'task.cancel()' in engine, 'parent cancellation propagates')
check('configuration: UUID' in engine and 'TraeCheckInConfigurationGate.shared.generation(for: instance.traeCheckInConfiguration)' in store and 'store.configRevision' not in store, 'Account carries per-instance configuration epoch instead of save revision')
didset = config[config.index('didSet {'):config.index('private struct EntryIndex')]
check('TraeCheckInConfigurationGate.shared.apply(' in didset and 'oldValue.instances.map(\\.traeCheckInConfiguration)' in didset and 'config.instances.map(\\.traeCheckInConfiguration)' in didset, 'all config assignments synchronously use production revocation entry')
check('TraeCheckInStore.shared.clear(id)' in didset and 'preparations[id] = nil' in store and 'engine.reset(id)' in store, 'config didSet synchronously clears preparation, resolution and engine flight')
check('credentials.invalidate(id)' in adapter and 'func invalidate(_ id: String)' in gate and 'mutate(id) { }' in gate, 'config adapter uses same locked credential/flight invalidation as keychain rotation')
check('before[id] != after[id]' in adapter and 'generations[id] = UUID()' in adapter and 'before[id]?.supports == true || after[id]?.supports == true' in adapter, 'only changed TRAE instance projections rotate tombstone epoch, including deletion and retype')
check('providerType: providerType.rawValue' in instance and 'credentialType: credentialType.rawValue, isEnabled: isEnabled' in instance and 'customBaseURL: effectiveCustomBaseURL' in instance, 'actual ProviderInstance projects exact provider, credential, enabled and effective URL fields')
check('@MainActor' in adapter and 'Task {' not in adapter and 'Task {' not in didset and 'ProviderKeychainHelper' not in adapter, 'revocation entry is synchronous MainActor with no async reconciliation or credential reads')
check('continuation.resume(returning: reply("{\\\"checked_in\\\":false}"))' in fixture and 'configurationGate.apply(previous: oldValue, current: configurations)' in fixture, 'suspended false fixture traverses the same production config adapter entry')
for label in ['disable-enable ABA', 'CN-international-CN ABA', 'delete-restore ABA', 'credential-type ABA', 'custom-endpoint ABA', 'retype-restore ABA']:
    check(label in fixture, 'real config transition fixture: ' + label)
check('stale false sends zero claims' in fixture and 'stale false never published' in fixture and 'unrelated instance untouched' in fixture, 'ABA fixtures require no claims/no stale publication and preserve other instances')
check('production config unchanged projection preserves epoch and observation' in fixture and 'stale preparation cannot register a flight' in fixture, 'unchanged configuration and stale preparation registration covered')
check('- feature/trae-checkin-20261205' in workflow and '- fix/trae-checkin-ui-20261205' in workflow and '- fix/trae-credit-missing-usage-20261206' in workflow and '- fix/trae-direct-balance-20261206' in workflow and '- fix/checkin-three-functions-20261206' in workflow and '- fix/checkin-full-notes-20261206' in workflow and 'python3 scripts/test_trae_checkin.py --require-swift' in workflow, 'TRAE feature/fix, three-function and full-notes branch pushes require Swift fixtures (not executed locally)')
check('github.event_name == \'push\'' in workflow and 'Build Minis for generic iOS device' in workflow and 'Package TrollStore-compatible IPA' in workflow, 'same push workflow retains complete native dependency/app/IPA build')
check('snapshot.identity == account.identity' in store and 'fresh.identity == account.identity' in store, 'fresh secret fingerprint compared before send and after reply')
check('self.currentAccount(account.id) == account' in store, 'send child rechecks live instance before transmission')
check('Task.detached' in store and 'ProviderKeychainHelper.loadOAuthString' not in ui, 'no UI body/main-thread check-in Keychain reads')
check('URLSessionConfiguration.ephemeral' in store and 'config.urlCredentialStorage = nil' in store and 'config.httpCookieStorage = nil' in store and 'config.urlCache = nil' in store, 'ephemeral transport without cookie/credential/cache persistence')
check('completionHandler(nil)' in store and 'didReceive challenge' not in store and 'serverTrust' not in store, 'all redirects refused, default TLS trust intact')
check('generationLock' in gate and 'ioLock' in gate and 'old?.1()' in gate, 'synchronous revocation and outside-lock cancellation')
check(config.count('account.hasPrefix("trae-") || account == "manual-oauth-token"') == 2 and 'TraeCheckInCredentialGate.shared.mutate(instanceId' in config, 'shared writes and deletes fence credentials immediately')
check('WorkBuddyOAuthCredentialGate.shared.mutate(instanceId: instanceId, write: write)' in config and 'preservesWorkBuddyCheckIn' in config, 'existing WorkBuddy rotation path retained')
check('TraeCheckInSection(instance: instance)' in view and 'WorkBuddyCheckInSection(instance: instance)' in view, 'fixed dedicated card wired without replacing WB')
check('.task(id: observationKey)' in ui and 'configStore.authRevision' in ui and 'store.configurationGeneration(instance.id)' in ui and 'configStore.configRevision' not in ui, 'visible credential/per-instance configuration epochs refresh status even after sync ABA')
check('TraeCheckInCredentialGate.shared.stamp(instance.id).generation.uuidString' in ui and 'String(configStore.authRevision)' not in ui, 'task identity uses instance credential epoch, not unrelated auth updates')
check('TraeCheckInStore.shared.suspend()' in app and '.onDisappear { store.clear(instance.id) }' in ui and '.onChange(of: scenePhase)' in ui, 'leaving foreground/detail invalidates observations and flights')
check('if scenePhase == .active' in ui and 'phase != .active' in ui and 'store.enterForeground(instance.id)' in ui, 'only visible foreground status refresh')
check('UserDefaults.standard.set(flags, forKey: key)' in store and 'Codable' not in engine and 'Calendar' not in engine and 'Asia/Shanghai' not in engine, 'only opt-in booleans persist; no local-day cache or persisted credentials/status')
check('case status, manual, automatic' in engine and 'setAutomatic' in engine and 'Toggle(' in ui and 'visible.insert(id).inserted' in engine, 'detail-only automatic opt-in with foreground entry deduplication')
check('body["credits"] as? NSNumber' in wire and 'CFGetTypeID(value) != CFBooleanGetTypeID()' in wire and 'value.doubleValue.isFinite, value.doubleValue >= 0' in wire, 'status credits require finite nonnegative JSON number, never boolean')
check('extra_credits"]' not in wire and 'balance' not in engine and 'reportedCredits' in wire, 'dashboard credits kept separate from entitlement balance and reward')
check('statusCredits: firstStatus.reportedCredits' in engine and 'statusCredits: confirmation.reportedCredits' in engine, 'initial query and post-claim confirmation publish their own credits')
check('Check-in status credits' not in ui and 'statusCredits' not in ui and 'traeRemainingBalance' in ui, 'check-in credits never masquerade as remaining balance in main card')
check('localizedDescription' not in store + engine + ui, 'only whitelisted error messages reach UI')
for name in source:
    check(project.count('/* ' + name + '.swift in Sources */') == 2
          and project.count('path = ' + name + '.swift;') == 1, 'exact Xcode source registration: ' + name)
    ids = re.findall(r'^\s*([A-F0-9]+) /\* ' + name + r'\.swift(?: in Sources)? \*/ =', project, re.M)
    check(len(ids) == 2 and all(len(x) == 24 for x in ids), 'valid unique PBX IDs: ' + name)
localized = json.loads((ROOT / 'src/ios/Localizable.xcstrings').read_text())['strings']
keys = set(re.findall(r'(?:Text|Toggle|Label)\("([^"\\]+)"', ui))
keys.update(re.findall(r'String\(localized: "([^"\\]+)"', ui))
for key in sorted(keys):
    translations = localized.get(key, {}).get('localizations', {})
    check(all(translations.get(lang, {}).get('stringUnit', {}).get('value', '').strip()
              for lang in ['en','zh-Hans','zh-Hant']), 'nonempty localized EN/zh-Hans/zh-Hant: ' + key)
check(fixture.count('await test(') == 67 and 'URLSession(' not in fixture and 'ProviderKeychainHelper' not in fixture, '67 actual production Swift offline fixture groups including auto/config races')
check('UIApplication.shared.applicationState == .active' in store, 'all account/send gates require current foreground state')
check('preparations[id] == preparation' in store and 'preparations.removeAll()' in store
      and 'preparations[id] = nil' in store, 'leave-detail/background/replacement revokes async preparation before any send')
rows = ui[ui.index('Section {'):ui.index('} header:')]
check(re.findall(r'(?:Text|Toggle)\("([^"\\]+)"', rows)
      == ['Remaining credits', 'Daily check-in', 'Automatic daily check-in']
      and rows.count('Text(') == 4 and rows.count('Toggle(') == 1 and rows.count('Button {') == 1
      and 'TraeCreditDisplay.amount(credit?.summary?.traeRemainingBalance)' in rows,
      'exact permanent functional labels in order, one pure-TRAE amount and one confirmed daily status')
check(not any(term in ui for term in ['creditRow(', 'creditValues(', 'usedTotal(', 'orderedEndpoints',
                                    'reportedCombinedBalance', 'Plan credits', 'Extra credits', 'General credits',
                                    'Work credits', 'Total credits (all sources)', 'reward(', 'streak(']),
      'no hidden plan/extra/endpoint/all-source/reward presentation helpers remain')
check(not any(term in rows for term in ['Queries when this detail page', 'Check-in is not available for TRAE international yet.',
                                       'reward(', 'streak(', 'statusCredits']),
      'three-row content excludes explanations and fabricated rewards/streaks/status-credit amounts')
footer = ui[ui.index('} footer:'):ui.index('.task(id: observationKey)')]
international_footer, domestic_footer = footer.split('} else {', 1)
check('if international {' in international_footer
      and 'Text("Check-in is not available for TRAE international yet.")' in international_footer
      and 'Text("Queries when this detail page is visible in the foreground; checks in automatically if enabled and not checked in.")' in domestic_footer,
      'TRAE preserves the exact real foreground/automatic explanation and separate international explanation')
check('Based on the check-in desk reference' not in ui and 'Manual only.' not in ui
      and 'Credit details come from' not in ui and 'Plan and extra' not in ui,
      'deleted protocol/category-detail prose stays removed without shortening the real check-in explanation')
check(re.search(r'private func message\(_ record: TraeCheckInEngine\.Record\?\) -> String\?', ui)
      and re.search(r'if let message = message\(record\)', footer) and 'Text(message)' in footer,
      'TRAE keeps optional safe error/auth status alongside complete explanatory footer')
footer_texts = re.findall(r'\bText\([^\n]*(?:\n\s*\.[^\n]+)*', footer)
check(bool(footer_texts) and all(re.search(r'\.fixedSize\(horizontal:\s*false,\s*vertical:\s*true\)', text)
                               for text in footer_texts)
      and not re.search(r'\.(?:lineLimit|truncationMode|clipped|clipShape|mask|minimumScaleFactor)\b', footer)
      and not re.search(r'\.frame\([^)]*\b(?:height|minHeight|maxHeight)\s*:', footer),
      'all TRAE explanation/status Texts expand vertically without truncation or fixed footer height')
check(not re.search(r'\b(?:Button|Toggle|Link|NavigationLink)\b', footer)
      and not any(term in footer for term in ['statusCredits', 'reward', 'streak', 'store.run(', 'setAutomatic(']),
      'TRAE footer has no unsupported action, status-credit reward, remaining balance or fake streak')
check('let lease = visible[id]' in store and 'visible[id] == lease' in store and 'visible[id] = nil' in store and 'visible.removeAll()' in store, 'detail lease fences preparation, exit and background synchronously')
check('if visible[id] != nil { visible[id] = UUID() }' in store and 'self.visible[id] == lease' in store and 'self.engine.automatic[id] == true' in store, 'toggle rotates lease and fences queued opt-in tasks before preparation')
check('flags.merging(engine.automatic) { _, current in current }' in store and 'await self.restoration?.value' in store and 'self.preferenceRevision == revision' in store and 'guard revision > self.revision' in store, 'restoration preserves current edits and other instances; writes fence delayed saves')
check(all(x in fixture for x in ['manual retry bypasses automatic claim cooldown', 'cooldown is bound to account and never blocks another instance', 'parent task cancellation revokes suspended automatic status']), 'runtime fixture sources cover manual backoff bypass, account isolation and parent cancellation')
check('self.now().addingTimeInterval(15 * 60)' in engine and 'self.automatic[id] != true || cooling' in engine, 'automatic claim backoff and opt-in guard')
check('case .cancelled: return nil' in wire and 'case .timedOut: return .timeout' in wire and 'return .tls' in wire, 'safe URL error categories; cancelled requests silent')
check(all(x not in wire + engine + store + ui for x in ['localizedDescription', 'String(describing: error)', 'error.userInfo']), 'no raw error/url/body reflection')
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
                    str(TRAE / 'TraeCheckInConfigurationGate.swift'),
                    str(TRAE / 'TraeCheckInEngine.swift'),
                    str(ROOT / 'scripts/trae-checkin-tests/main.swift'),
                    '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=90)
