#!/usr/bin/env python3
"""Offline integration checks: no account data, login, or provider requests."""
import argparse
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'
args = argparse.ArgumentParser()
args.add_argument('--require-swift', action='store_true')
options = args.parse_args()
checks = 0

def check(ok, name):
    global checks
    if not ok:
        raise SystemExit('FAIL ' + name)
    checks += 1
    print('PASS ' + name)

def src(path):
    return (IOS / (path + '.swift')).read_text()

def clean(source):
    return re.sub(r'\s+', '', re.sub(r'(?m)^\s*//.*$', '', source))

rows = [
    ('workBuddyChina', 'WorkBuddy 中国版', '使用 WorkBuddy 登录', 'WorkBuddyChina'),
    ('workBuddyAI', 'WorkBuddy AI（国际版）', '使用 WorkBuddy AI 账号登录（国际版）', 'WorkBuddyAI'),
    ('raccoon', '小浣熊（商汤）', '使用小浣熊账号登录（非官方接口）', 'Raccoon'),
    ('autoClaw', 'AutoClaw（智谱 AutoGLM）', '使用智谱账号登录（手机验证码，非官方接口）', 'AutoClaw'),
    ('trae', 'Trae（字节跳动）', '使用 Trae 账号登录（内置浏览器，非官方接口）', 'Trae'),
    ('traeInternational', 'Trae 国际版', '使用 Trae 国际版账号登录（内置浏览器，非官方接口）', 'Trae')]
provider = src('Providers/ProviderTypes')
add = src('Views/Providers/AddProviderView')
detail = src('Views/Providers/ProviderInstanceDetailView')
config = src('Providers/ProviderConfigStore')
factory = src('Providers/LLMProviderFactory')
chat = src('Agent/Chat/AIChatViewModel+ProviderFactory')
proj = (IOS / 'Minis.xcodeproj/project.pbxproj').read_text()
keys = [x[0] for x in rows]
selector = add.split('private var visibleProviderTypes:', 1)[1].split('@ViewBuilder', 1)[0]
order = re.findall(r'^    case (\w+)$', provider.split('    case unsupported')[0], re.M)
check(order[-6:] == keys, 'six new entries in screenshot order')
check('ProviderType.allCases.filter' in selector and 'ForEach(visibleProviderTypes' in add and not any('.'+k in selector for k in keys), 'entries not filtered from native list')
check('case' + ','.join('.' + k for k in keys) + ':return[.oauth]' in clean(add), 'account login required')
for key, name, subtitle, route in rows:
    check(f'case .{key}: return "{name}"' in provider and f'case .{key}: return "{name}"' in add and f'case .{key}:\n            return "{subtitle}"' in provider, key + ' title and login description')
    check('make' + route + 'Provider(' in factory and 'make' + route + 'Provider(' in chat and f'(.{key}, _)' in config, key + ' model catalog and chat')
    check('.'+key in detail.split('private func oauthLogin')[1].split('private func oauthLogout')[0] and '.'+key in detail.split('private func oauthLogout')[1].split('private func oauthCopyToken')[0], key + ' sign-in and sign-out dispatch')
for view in (add,detail):
    check('WorkBuddyInteractiveSignIn.run(' in view and '.workBuddyAI ? .international : .china' in view, 'region-aware WorkBuddy authorization')
    check('site: .international)' in view and 'site: .china)' in view, 'distinct Trae sites')
    check('RaccoonOAuthManager.shared.login(' in view and 'AutoClawLoginSheet(instanceId:' in view, 'Raccoon and AutoClaw login')
check('WorkBuddyChinaOAuthFlow.begin(region: region)' in add and 'WorkBuddyChinaOAuthFlow.pollToken(for: login, region: region)' in add and 'domain: token.domain, region: region' in add, 'WorkBuddy region stable throughout')
check('guard stillCurrent()' in add and 'selectedType == type, requestID == pendingInstanceId' in add, 'stale login cannot complete a different draft')
check('expectedSite: TraeAPI.Site? = instance.providerType == .traeInternational ? .international : .china' in factory and 'expectedSite: instance.providerType == .traeInternational ? .international : .china' in config, 'Trae catalog and chat stay in region')
check('AutoClawAPI.sendCode(' in src('Views/Providers/AutoClawLoginSheet') and 'AutoClawAPI.login(' in src('Views/Providers/AutoClawLoginSheet'), 'SMS flow wired')
for family in ('Trae','WorkBuddy'):
    ui = src(f'Providers/{family}/{family}CheckInSection')
    check(f'{family}CheckInSection(instance: instance)' in detail and 'guard !international else' in ui and 'intent: .manual' in ui and 'intent: .status' in ui, family + ' check-in and refresh are distinct')
workbuddy_store = src('Providers/WorkBuddy/WorkBuddyCheckInStore')
workbuddy_engine = src('Providers/WorkBuddy/WorkBuddyCheckInEngine')
check('checkIns.refreshStatusOnPageEntry(instanceId)' in detail and 'pageEntryStatusCooldown: TimeInterval = 5 * 60' in workbuddy_store and 'pageEntryStatusTasks[id] == nil' in workbuddy_store and 'refreshStatusOnPageEntry(instance.id)' not in src('Providers/WorkBuddy/WorkBuddyCheckInSection'), 'WorkBuddy page-entry refresh throttled at stable screen boundary')
check('if intent != .status {' in workbuddy_engine and 'records[id]?.balance = nil' in workbuddy_engine and 'guard let remaining = credits.remainingCredits else { throw Failure.invalidResponse }' in workbuddy_engine, 'WorkBuddy passive refresh preserves last valid balance')
detail_store = src('Providers/ProviderConfigStore')
check('let split = store.partitionedEntries(for: instance.id)' in detail and 'partitionedEntriesByInstance.removeAll' in detail_store and 'func partitionedEntries(for instanceId: String)' in detail_store, 'provider detail reuses cached visible/hidden model groups')
paths = [IOS/'Views/Providers/AutoClawLoginSheet.swift',IOS/'Providers/Quota/NativeBalanceRefreshCoordinator.swift']
for family in ('AutoClaw','WorkBuddy','Trae','Raccoon'):
    paths.extend(sorted((IOS/'Providers'/family).glob('*.swift')))
check(len(paths) == 34, 'all 34 new production Swift sources present')
for path in paths:
    check(proj.count(f'/* {path.name} in Sources */') == 2 and proj.count(f'path = {path.name};') == 1, 'Xcode source ' + path.name)
check('ChatOptimizer.swift' not in proj and 'SpeedTest.xcstrings' not in proj, 'no optimizer or batch speed-test target')
print(f'STATIC: {checks}/{checks}')
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP Swift fixture: swiftc unavailable')
    raise SystemExit(1 if options.require_swift else 0)
fixtures = ['WorkBuddy/WorkBuddyRegion', 'WorkBuddy/WorkBuddyCreditSummary', 'WorkBuddy/WorkBuddyCheckInEngine', 'Trae/TraeCheckInProtocol', 'Trae/TraeCreditSummary', 'Trae/TraeCheckInEngine']
with tempfile.TemporaryDirectory() as out:
    exe = str(Path(out)/'test')
    subprocess.run([swiftc,'-swift-version','5','-parse-as-library',*[str(IOS/'Providers'/(path+'.swift')) for path in fixtures], str(ROOT/'scripts/fixtures/ProviderCheckInRegression.swift'),'-o',exe], check=True)
    subprocess.run([exe],check=True,timeout=60)
