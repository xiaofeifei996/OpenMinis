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
check('let streamTrueDirective = #' in openai and 'words.range(of: streamTrueDirective, options: .regularExpression)' in openai and 'lower.contains("please set") && lower.contains("stream") && lower.contains("true")' not in openai, 'stream-only wording: stream=true must be an explicit directive, not disconnected words')
check('"streaming mode only"' in openai and all(phrase in openai for phrase in ['只接受流式', '仅接受流式', '只支持流式', '仅支持流式']), 'stream-only wording: Jarvis and Chinese-only capability errors are recognized')
check('of: #"[^a-z0-9_]+"#' in openai and 'paddedWords.contains(" " + $0 + " ")' in openai, 'stream-only wording: normalize punctuation and whitespace with whole-word phrase matching')
check('guard statusCode == 400 || statusCode == 422 else { return false }' in openai, 'stream-only wording: authentication, rate-limit, and 5xx responses cannot learn the gate')
check('JSONSerialization.jsonObject(with: data)' in openai and 'messageTexts.append(contentsOf: candidates.compactMap' in openai, 'stream-only wording: JSON Unicode escapes are decoded before checking error messages')
check('func matchesEdgeHTMLFailure(statusCode: Int, body: String) -> Bool' in openai and 'guard [502, 503, 504, 520, 521, 522, 523, 524].contains(statusCode) else { return false }' in openai, 'edge HTML 5xx: only gateway statuses are eligible')
check('guard [502, 503, 504, 520, 521, 522, 523, 524].contains(statusCode) else { return false }' in openai and 'head.hasPrefix("<!doctype html") || head.hasPrefix("<html")' in openai, 'edge HTML 5xx: an HTML body is required, not a JSON relay error')
check('if NonStreamUnsupportedGate.shared.matchesEdgeHTMLFailure(statusCode: statusCode, body: body)' in openai and '[nonstream-fallback] \\(networkTag) edge HTML \\(statusCode) for stream=false, retrying over SSE' in openai, 'edge HTML 5xx on stream=false retries the message over SSE')
check('guard statusCode == 400 || statusCode == 422 else { return false }' in openai and 'matchesEdgeHTMLFailure' not in openai.split('func matchesEdgeHTMLFailure',1)[0].split('func matches(',1)[1], 'edge HTML 5xx: capability matcher still excludes 5xx')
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
    jarvis = (
        '贾维斯只接受流式输出，请在客户端把 stream 设为 true 后再试。 '
        'Jarvis answers in streaming mode only; set stream to true.'
    )
    cases = [
        (400, 'This site only accepts streaming requests; please set "stream": true.', True),
        (400, '{"message":"This site only accepts streaming requests; please set \\\"stream\\\": true."}', True),
        (422, 'This endpoint only supports streaming requests.', True),
        (400, 'Non-stream chat request is currently not supported', True),
        (400, 'Stream must be set to true', True),
        (400, 'Invalid model name', False),
        (429, 'This site only accepts streaming requests', False),
        (500, 'please set stream to true', False),
        (400, jarvis, True),
        (400, json.dumps({'error': {'message': jarvis}}, ensure_ascii=False), True),
        (422, json.dumps({'error': {'message': jarvis}}, ensure_ascii=True), True),
        (400, 'Jarvis answers in streaming mode only.', True),
        (400, '贾维斯只接受流式输出，请在客户端把 stream 设为 true 后再试。', True),
        (422, '本站仅支持流式请求。', True),
        (400, '接口仅接受流式输出。', True),
        (422, '接口只支持流式请求。', True),
        (400, json.dumps({'message': '本站仅支持流式请求。'}), True),
        (422, json.dumps({'error': {'msg': '接口只接受流式输出。'}}), True),
        (400, json.dumps({'error': '接口仅接受流式输出。'}), True),
        (400, 'Set stream to true.', True),
        (422, 'PLEASE SET "STREAM": TRUE', True),
        (400, 'set `stream` = true', True),
        (400, "Please set 'stream' to true.", True),
        (422, 'Please set the stream parameter to true.', True),
        (400, 'Set the stream field: true', True),
        (400, 'Jarvis answers in STREAMING\n\tMODE   ONLY; set stream to true.', True),
        (400, 'Please set “stream”: true.', True),
        (422, 'Stream needs to be true.', True),
        (400, 'Stream has to be set to true.', True),
        (400, 'Use streaming output only.', True),
        (400, 'This site only accepts streaming output.', True),
        (422, 'This endpoint only supports streaming mode.', True),
        (400, 'please set verbose to true; stream output is malformed', False),
        (400, 'please set stream to false; true is invalid here', False),
        (422, 'Invalid tool argument: true is not allowed; stream was requested', False),
        (400, 'stream disconnected', False),
        (400, 'Invalid stream token', False),
        (400, 'Unknown stream parameter', False),
        (400, 'Streaming is not supported.', False),
        (400, 'streaming mode onlyness is invalid', False),
        (400, 'nostreaming mode only is an invalid setting', False),
        (400, '{"error":{"message":"Invalid model name","stream":true}}', False),
        (400, 'The true value is invalid; please set max_tokens before opening the stream', False),
        (400, 'set stream to true_value', False),
        (400, 'Stream must be true_value', False),
        (422, 'Stream must be set to true_value', False),
        (400, 'set stream_mode to true', False),
        (400, '{"code":11101,"message":"stream mode unsupported"}', True),
        (400, 'error 11101: invalid model', False),
        (422, '{"code":11101,"message":"Non-stream chat is not supported"}', True),
        (400, '', False),
        (422, 'No quota left', False),
    ]
    # Even the exact reported capability message cannot learn the gate when
    # the response is authentication, throttling, a success, or a 5xx error.
    cases.extend((status, jarvis, False) for status in [200, 401, 403, 404, 408, 409, 429, 500, 502, 503, 504, 529])
    # Edge/CDN HTML failure pages seen on a streaming-only relay when the
    # non-streaming POST is refused before the model runs. Kept separate from
    # the capability matcher: only these gateway statuses plus markup qualify.
    cf_page = (
        '<!DOCTYPE html><!--[if lt IE 7]> <html class="no-js ie6 oldie" lang="en-US"> <![endif]-->'
        '<!--[if IE 7]> <html class="no-js ie7 oldie" lang="en-US"> <![endif]-->'
        '<!--[if IE 8]> <html class="no-js ie8 oldie" lang="en-US"> <![endif]-->'
        '<html lang="en-US"><head><title>example.com | 502: Bad gateway</title></head>'
        '<body><h1>Bad gateway</h1><p>Error code 502</p></body></html>'
    )
    edge_cases = [
        (502, cf_page, True),
        (503, '<html><body>maintenance</body></html>', True),
        (504, '<!doctype html><title>Gateway Timeout</title>', True),
        (520, '<!DOCTYPE HTML><html><body>unknown error</body></html>', True),
        (523, '<html>origin is unreachable</html>', True),
        (502, '  \n<!DOCTYPE html><html></html>', True),
        (502, '<HTML><head></head></HTML>', True),
        (502, jarvis, False),
        (502, '{"error":{"message":"bad gateway"}}', False),
        (502, '{"error":{"message":"broken <html>"}}', False),
        (502, 'Bad gateway', False),
        (502, 'upstream <html> fragment without doctype start', False),
        (502, '', False),
        (502, '<?xml version="1.0"?><html></html>', False),
        (400, '<!DOCTYPE html>', False),
        (200, '<!DOCTYPE html>', False),
        (401, '<html></html>', False),
        (403, '<html></html>', False),
        (429, '<html></html>', False),
        (500, '<!DOCTYPE html>', False),
    ]
    # Swift uses \\u{...}, not JSON's \\uXXXX, for source literals. Keep literal
    # Unicode here; json.dumps still escapes backslashes inside JSON bodies.
    case_rows = ',\n'.join(f'({status}, {json.dumps(body, ensure_ascii=False)}, {str(expected).lower()})' for status, body, expected in cases)
    edge_rows = ',\n'.join(f'({status}, {json.dumps(body, ensure_ascii=False)}, {str(expected).lower()})' for status, body, expected in edge_cases)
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
        let key = "fixture-instance|https://relay.invalid|fixture-model"
        let otherInstance = "other-instance|https://relay.invalid|fixture-model"
        let otherModel = "fixture-instance|https://relay.invalid|other-model"
        let otherBase = "fixture-instance|https://other-relay.invalid|fixture-model"
        guard !gate.contains(key) && !gate.contains(otherInstance) && !gate.contains(otherModel) && !gate.contains(otherBase) else {{
            fatalError("matching alone must not mutate the learned gate")
        }}
        gate.insert(key)
        gate.insert(key)
        guard gate.contains(key) && !gate.contains(otherInstance) && !gate.contains(otherModel) && !gate.contains(otherBase) else {{
            fatalError("learned streaming gate must remain isolated per instance/base/model")
        }}
        print("PASS Swift: non-stream rejection matcher ({len(cases)} cases)")
        let edgeCases: [(Int, String, Bool)] = [{edge_rows}]
        for (status, body, expected) in edgeCases {{
            let actual = gate.matchesEdgeHTMLFailure(statusCode: status, body: body)
            guard actual == expected else {{ fatalError("unexpected edge match status=\\(status), body=\\(body)") }}
        }}
        print("PASS Swift: edge HTML 5xx detection ({len(edge_cases)} cases)")
        print("PASS Swift: non-stream learned gate isolation and idempotence")
    }}
}}
'''
    harness_path = Path(out)/'NonStreamFallbackRegression.swift'
    harness_path.write_text(harness)
    matcher_exe = str(Path(out)/'nonstream-matcher')
    subprocess.run([swiftc,'-swift-version','5','-parse-as-library',str(harness_path),'-o',matcher_exe],check=True)
    subprocess.run([matcher_exe],check=True,timeout=20)
