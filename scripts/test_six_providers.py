#!/usr/bin/env python3
"""Offline integration checks: no account data, login, or provider requests."""
import argparse
import json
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
openai = src('Providers/OpenAI/OpenAIProvider')
check('only accepts streaming requests' in openai and 'only supports streaming requests' in openai, 'stream-only wording: accepted/allowed streaming requests are recognized')
check('lower.contains("please set") && lower.contains("stream") && lower.contains("true")' in openai, 'stream-only wording: explicit JSON stream=true request is recognized')
check('NonStreamUnsupportedGate.shared.insert(nonStreamGateKey)' in openai and 'retrying over SSE' in openai and 'return try await sendMessageViaStream(' in openai, 'matched non-stream 400 retries SSE and remembers the provider/model gate')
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

    # Compile the actual production matcher in isolation so this regression
    # covers wording variants, status gating, and false-positive rejection.
    source = src('Providers/OpenAI/OpenAIProvider')
    start = source.index('private final class NonStreamUnsupportedGate')
    open_brace = source.index('{', start)
    depth, end = 0, None
    for index in range(open_brace, len(source)):
        if source[index] == '{': depth += 1
        elif source[index] == '}':
            depth -= 1
            if depth == 0:
                end = index + 1
                break
    if end is None: raise SystemExit('FAIL unterminated NonStreamUnsupportedGate')
    matcher = source[start:end]
    cases = [
        (400, 'This site only accepts streaming requests; please set "stream": true.', True),
        (400, '{"message":"This site only accepts streaming requests; please set \\\"stream\\\": true."}', True),
        (422, 'This endpoint only supports streaming requests.', True),
        (400, 'Non-stream chat request is currently not supported', True),
        (400, 'Stream must be set to true', True),
        (400, 'Invalid model name', False),
        (429, 'This site only accepts streaming requests', False),
        (500, 'please set stream to true', False),
    ]
    case_rows = ',\n'.join(f'({status}, {json.dumps(body)}, {str(expected).lower()})' for status, body, expected in cases)
    harness = f'''import Foundation
{matcher}
@main struct NonStreamFallbackRegression {{
    static func main() {{
        let gate = NonStreamUnsupportedGate.shared
        let cases: [(Int, String, Bool)] = [{case_rows}]
        for (status, body, expected) in cases {{
            let actual = gate.matches(statusCode: status, body: body)
            guard actual == expected else {{ fatalError("unexpected match status=\\(status), body=\\(body)") }}
        }}
        print("PASS Swift: non-stream rejection matcher (8 cases)")
    }}
}}
'''
    harness_path = Path(out)/'NonStreamFallbackRegression.swift'
    harness_path.write_text(harness)
    matcher_exe = str(Path(out)/'nonstream-matcher')
    subprocess.run([swiftc,'-swift-version','5','-parse-as-library',str(harness_path),'-o',matcher_exe],check=True)
    subprocess.run([matcher_exe],check=True,timeout=20)
