"""Static checks for the Trae Remote (Auto) transport.

The Swift suite proves the parser and body shapes; these checks guard the
things a compile cannot: that Auto is routed to the session wire, that the IDE
wire keeps its existing behaviour for named models, and that no credential or
upstream body can reach the UI through the new error path.
"""

from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
WIRE = ROOT / 'src/ios/Providers/Trae/TraeRemoteWire.swift'
AGENT = ROOT / 'src/ios/Providers/Trae/TraeRemoteAgentProvider.swift'
PROVIDER = ROOT / 'src/ios/Providers/Trae/TraeRemoteProvider.swift'
IDE = ROOT / 'src/ios/Providers/Trae/TraeAPI.swift'
FACTORY = ROOT / 'src/ios/Providers/LLMProviderFactory.swift'
AGENT_FACTORY = ROOT / 'src/ios/Agent/Chat/AIChatViewModel+ProviderFactory.swift'
PBX = ROOT / 'src/ios/Minis.xcodeproj/project.pbxproj'

failures = []


def check(condition, message):
    if not condition:
        failures.append(message)


def text(path):
    return path.read_text(encoding='utf-8')


wire = text(WIRE)
agent = text(AGENT)
provider = text(PROVIDER)
factory = text(FACTORY)
agent_factory = text(AGENT_FACTORY)

# 0. Privacy stop: no Remote Auto request may reach auth or the network.
check('static let sessionsEnabled = false' in wire,
      'Remote sessions must be disabled, not created and deleted later')
for source, label, signature in (
    (agent, 'agent', 'func streamAgentMessageClamped('),
    (provider, 'provider', 'func streamMessage('),
):
    entry = source.split(signature, 1)[1]
    body = entry.split('AsyncThrowingStream<', 1)[1].split('{', 1)[1].lstrip()
    check(body.startswith('guard TraeRemoteWire.sessionsEnabled else {'),
          f'{label} must block at the very start of its streaming entry point')
    check(body.index('throw LLMError.providerError(') < body.index('validAccessToken('),
          f'{label} must reject before credential access or refresh')
    check('TraeRemoteWire.unavailableMessage(isInternational: isInternational)' in body,
          f'{label} must explain the local block instead of retrying the remote path')
check('for try await chunk in try await streamMessage(' in provider,
      'one-shot calls must pass through the same blocked entry point')
check('Remote Auto is disabled to prevent account-side task sync' in
      text(ROOT / 'scripts/trae-remote-tests/main.swift'),
      'Swift runtime must verify the disabled policy and both messages')

# 1. The Auto route exists and is keyed on the Auto predicate, not a model list.
check('enum TraeRoute' in provider, 'TraeRoute must exist')
check('TraeAPI.isAuto(modelId)' in provider,
      'Auto routing must reuse TraeAPI.isAuto instead of a hardcoded model list')
check('usesRemoteSession' in factory and 'usesRemoteSession' in agent_factory,
      'both provider factories must consult the Auto route')

# 2. Auto never sends a model name or an effort tier on the session wire.
# Comments explain the failure (they name the field), so only code counts.
def code_only(source):
    lines = []
    for line in source.splitlines():
        stripped = line.strip()
        if stripped.startswith('//'):
            continue
        lines.append(line)
    return '\n'.join(lines)


wire_code = code_only(wire)
check('strategy: isAuto ? "auto" : "manual"' in wire_code,
      'Auto must select the auto strategy explicitly')
check('modelName: isAuto ? "" : trimmed' in wire_code,
      'Auto must send an empty model name')
for forbidden in ('reasoning_effort', 'thinking_type', '"thinking"'):
    check(forbidden not in wire_code,
          f'the session wire must not carry {forbidden}; that is the failing IDE field set')

# 3. Named models keep the IDE wire.
check('makeTraeProvider(instance: instance, model: entry.model)' in factory,
      'the IDE provider must still be built for named models')
check('inlineFunction' in text(IDE), 'the IDE wire keeps its inline_chat mapping')

# 4. The web fingerprint is separate from the IDE fingerprint.
check('X-Trae-Client-Type' in wire and '"web"' in wire,
      'the remote gate needs the web client type')
check('X-Trae-Client-Type' not in text(IDE),
      'the IDE header set must not be polluted with web headers')

# 5. Remote sandbox tools are never surfaced as local tool calls.
check('"finish"' in wire, 'the finish tool must be recognised as the answer')
check('EnvironmentSetup' not in wire,
      'specific sandbox tool names must not be special-cased')
check('Remote sandbox tools are never exposed' in wire,
      'the invariant must be documented where it is enforced')

# 6. Errors are classified, never echoed.
check('func describe(' in wire, 'a safe classifier must exist')
check('root["message"]' not in wire and 'root["detail"] as? String' not in wire,
      'the classifier must not read raw upstream message text into the description')
check('upstream text' not in agent, 'the agent transport must not interpolate upstream bodies')
check("LocalizedDescription" not in agent,
      'no system error text should be forwarded verbatim')

# 7. New files are registered in the Xcode project.
pbx = text(PBX)
for name, ref in (
    ('TraeRemoteWire.swift', 'D0A0B0C0D0E0F01600000002'),
    ('TraeRemoteAgentProvider.swift', 'D0A0B0C0D0E0F01700000002'),
    ('TraeRemoteProvider.swift', 'D0A0B0C0D0E0F01800000002'),
):
    check(pbx.count(name) >= 4, f'{name} must be referenced as file, group member, build file and source')
    check(ref in pbx, f'{name} file reference must be present')

# 8. No credential is logged.
for source, label in ((agent, 'agent'), (provider, 'provider'), (wire, 'wire')):
    check(not re.search(r'logger\.(info|debug|error)\([^)]*token', source),
          f'{label} must not log the access token')

# 9. Regression: chat previously prepended basePath to an already-prefixed path.
for source, label in ((agent, 'agent'), (provider, 'provider')):
    check('guard let createURL = TraeRemoteWire.sessionURL(origin: origin) else' in source,
          f'{label} must use the shared, runtime-tested session URL')
    check('endpoint(TraeRemoteWire.sessionsPath)' not in source,
          f'{label} must not pass a fully prefixed path through another prefix helper')
check('URL(string: sessionRoot(origin) + sessionsPath)' in wire,
      'shared session URL must append the fully prefixed path exactly once')
check('origin.hasSuffix("/") ? String(origin.dropLast()) : origin' in wire,
      'the one trailing-slash normalizer must be shared by both URLs')
check('chat and Quick Test session URL contains the API prefix exactly once' in
      text(ROOT / 'scripts/trae-remote-tests/main.swift'),
      'Swift runtime must verify the exact session URL')

# 10. Regression: a 409 used to be indistinguishable between create and events.
for source, label in ((agent, 'agent'), (provider, 'provider')):
    check('TraeRemoteWire.describeCreateFailure(' in source,
          f'{label} must label a failed create through the shared classifier')
    check('stage: .readEvents' in source, f'{label} must label a failed event stream')
    check('TraeRemoteWire.eventsURL(' in source and 'origin: origin' in source,
          f'{label} must build the events URL through the shared helper')
for source, label in ((agent, 'agent'), (provider, 'provider')):
    check('status: http.statusCode, body: data' in source,
          f'{label} must pass the failed create body to the bounded-code parser')
check('a failed create may add only a bounded business code' in
      text(ROOT / 'scripts/trae-remote-tests/main.swift'),
      'Swift runtime must prove only a bounded code is surfaced')
check('isTransientCreateConflict' not in agent,
      'the chat transport must not retry a create: it adds another stuck session')
check('isTransientCreateConflict' not in provider,
      'the single-shot Quick Test path must not add a hidden retry')
check('an in-progress conflict is reported, never retried' in
      text(ROOT / 'scripts/trae-remote-tests/main.swift'),
      'Swift runtime must pin the in-progress conflict to reporting only')
check('agentType: "solo_agent"' in wire,
      'a Remote create must send SoloAgent, not the directory id')
check('"agent_id"' not in wire.split('static func createBody')[1].split('// MARK: - Query flattening')[0],
      'the vendor omits agent_id for Remote sessions')
check('encodeJSONString(turn.query)' in wire,
      'query must be JSON.stringify(text), not the bare transcript')
check('the create body matches the vendor\'s Remote shape' in
      text(ROOT / 'scripts/trae-remote-tests/main.swift'),
      'Swift runtime must prove the corrected create body')
for source, label in ((agent, 'agent'), (provider, 'provider')):
    check('await self.discardSession(token: token, sessionId: sessionId)' in source,
          f'{label} must drop the account-side session when the turn ends')
    check(source.count('await self.discardSession(token: token, sessionId: sessionId)') == 3,
          f'{label} must clean up on success, cancellation and failure alike')
check('a finished turn deletes its account-side session' in
      text(ROOT / 'scripts/trae-remote-tests/main.swift'),
      'Swift runtime must pin the delete URL and refuse an empty id')
check('events URL keeps the API prefix once even with a trailing-slash origin' in
      text(ROOT / 'scripts/trae-remote-tests/main.swift'),
      'Swift runtime must verify the exact events URL')
check('create and events failures are distinguishable and name the HTTP status' in
      text(ROOT / 'scripts/trae-remote-tests/main.swift'),
      'Swift runtime must prove the two stages are not one sentence')
for source, label in ((agent, 'agent'), (provider, 'provider')):
    check("Trae's remote session request failed (HTTP \\(http.statusCode))." not in source,
          f'{label} must not keep an unlabelled failure string')

if failures:
    print('FAIL')
    for failure in failures:
        print(' -', failure)
    sys.exit(1)
print('All Trae remote static checks passed')
