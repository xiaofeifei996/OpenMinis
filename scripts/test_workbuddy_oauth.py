#!/usr/bin/env python3
"""Offline production OAuth gate/manager/Flow fixtures; no credentials or sockets.
A missing swiftc is SKIP, never a runtime pass. --require-swift makes it fatal.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

ROOT = Path(__file__).resolve().parents[1]
WB = ROOT / 'src/ios/Providers/WorkBuddy'
manager = (WB / 'WorkBuddyChinaOAuthManager.swift').read_text()
gate = (WB / 'WorkBuddyOAuthCredentialGate.swift').read_text()
flow = (WB / 'WorkBuddyChinaOAuthFlow.swift').read_text()
classifier = (WB / 'WorkBuddyCheckInOAuthError.swift').read_text()
store = (WB / 'WorkBuddyCheckInStore.swift').read_text()
config = (ROOT / 'src/ios/Providers/ProviderConfigStore.swift').read_text()
project = (ROOT / 'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
fixture = (ROOT / 'scripts/workbuddy-oauth-tests/main.swift').read_text()
checks = 0
def check(condition, message):
    global checks
    if not condition:
        raise AssertionError(message)
    checks += 1
    print('PASS OAuth static:', message)

check('NSLock()' in gate and 'Task {' not in gate and 'await ' not in gate,
      'credential-free synchronous gate uses no actor hop')
check(not re.search(r'(accessToken|refreshToken|Keychain|UserDefaults|URLSession)\s*[:=]', gate),
      'gate stores generations and cancellation only, never credential bytes')
commit = gate[gate.index('func commit('):gate.index('func register(')]
check(commit.index('lock.lock()') < commit.index('guard isCurrent(stamp)') < commit.index('return write()')
      and 'defer { lock.unlock() }' in commit, 'generation check and complete rotation share one lock')
mutate = gate[gate.index('func mutate<'):gate.index('func invalidate(')]
check(mutate.index('generations[instanceId] = UUID()') < mutate.index('let result = write()')
      < mutate.index('lock.unlock()') < mutate.index('previous?.cancel()'),
      'explicit writes advance generation synchronously; cancellation callbacks run unlocked')
check('flights[stamp.instanceId]?.id == id' in gate and 'refreshTasks[instanceId]?.id == id' in manager,
      'old cleanup cannot remove replacement flight or cancellation hook')
check('gate.register(stamp, id: id) { task.cancel() }' in manager,
      'non-MainActor invalidation cancels the old manager task without async hop')
check('gate.snapshot(instanceId: instanceId) { read(instanceId) }' in manager
      and 'guard read(instanceId) == credentials else { return false }' in manager,
      'credential snapshot read and commit comparison are fenced')
check('guard region(instanceId) == originalRegion else' in manager and 'instance.isEnabled' in manager
      and 'instance.credentialType == .oauth' in manager, 'refresh checks live provider/region/mode/enabled before commit')
check('!hasRefresh && expiryString == nil && credentials["workbuddy-refresh-expiry"] == nil' in manager
      and 'if !hasRefresh { throw ManagerError.refreshExpired }' in manager,
      'only pure imported access without expiry metadata bypasses refresh')
check('expiry.isFinite, expiry > timestamp' in manager and 'expiry > timestamp + 300 || !hasRefresh || refreshExpired' in manager,
      'known expired OAuth fails closed; unexpired access-only token is usable')
save = config[config.index('static func saveOAuthString('):config.index('static func loadOAuthString(')]
delete = config[config.index('static func deleteOAuthString('):config.index('// BEGIN ModelRefreshOutcome')]
for text, operation in [(save, 'replace'), (delete, 'remove')]:
    check('account == "manual-oauth-token" || account.hasPrefix("workbuddy-")' in text
          and 'WorkBuddyOAuthCredentialGate.shared.mutate(instanceId: instanceId' in text,
          'all token/UID/domain/enterprise/expiry helper ' + operation + ' entries fenced even off actor')
check('clearWorkBuddyOAuthMetadataRaw(instanceId: instanceId, caller: caller)' in save
      and 'clearWorkBuddyOAuthMetadataRaw(instanceId: instanceId, caller: caller)' in delete
      and 'kSecReturnAttributes as String: true' in delete,
      'manual token removal/replacement clears old WorkBuddy metadata without reading secret values')
rotation = save[save.index('static func writeWorkBuddyOAuthRotation('):save.index('private static func writeOAuthStringRaw(')]
check('writeOAuthStringRaw(' in rotation and 'saveOAuthString(' not in rotation
      and '.mutate(' not in rotation and 'credentialsReplaced(' not in rotation,
      'implicit rotation raw sink neither reenters lock nor resets check-in')
observer = config[config.index('@Published private(set) var config:'):config.index('private struct EntryIndex')]
check('oldValue.instances != config.instances' in observer and 'current == nil' in observer
      and 'WorkBuddyOAuthCredentialGate.shared.invalidate(instanceId: previous.id)' in observer,
      'central config observer covers removal/bulk delete/restore/sync/retype/disable')
check('case http(status: Int)' in flow and 'throw FlowError.http(status: http.statusCode)' in flow,
      'real Flow retains HTTP status rather than flattening 401/5xx to invalid response')
check('WorkBuddyCheckInOAuthError.failure(error)' in store and 'catch { throw WorkBuddyCheckInEngine.Failure.authentication }' not in store,
      'Store uses typed safe mapper, not all-errors authentication')
check('if let url = error as? URLError' in classifier and 'return .network' in classifier
      and 'case .notSignedIn, .refreshExpired: return .authentication' in classifier
      and '.server(let code, _)' in classifier and 'localizedDescription' not in classifier.replace('or localizedDescription', ''),
      'network/auth/server/malformed classification drops original server message')
for name in ['WorkBuddyOAuthCredentialGate.swift', 'WorkBuddyCheckInOAuthError.swift']:
    check(project.count('/* ' + name + ' in Sources */') == 2 and project.count('path = ' + name + ';') == 1,
          'Xcode source registered once: ' + name)
check(fixture.count('try await test(') >= 18 and 'URLProtocol' in fixture and 'Task.detached' in fixture,
      '18+ deterministic production fixtures include concurrent revocation and offline Flow transport')
check('fatalError("unexpected Keychain' in fixture and 'URLSession.shared' not in fixture,
      'fixture defaults trap credential access; refresh transport is intercepted')
print(f'PASS {checks} OAuth static contracts')
compiler = shutil.which('swiftc')
if not compiler:
    print('SKIP OAuth Swift runtime: swiftc unavailable; production gate/manager/Flow/error fixtures NOT compiled or executed')
    sys.exit(1 if '--require-swift' in sys.argv else 0)
with tempfile.TemporaryDirectory(prefix='workbuddy-oauth-offline-') as tmp:
    binary = Path(tmp) / 'oauth-tests'
    # Real legacy fixture is scripts/workbuddy-oauth-tests/main.swift (NOT a
    # scripts/fixtures/WorkBuddyOAuthRegression.swift). Do not rewrite or replace
    # its 18+ cases. The exact production manager's new default persist closure
    # needs this app-only symbol to typecheck, even though every legacy manager
    # injects persist. Trap on access: it must never silently fake a runtime pass.
    cache_stub = Path(tmp) / 'OfflineProviderCredentialCache.swift'
    cache_stub.write_text('''// Explicit offline FAKE; legacy injected sinks must not use it.
import Foundation
enum ProviderCredentialCache {
    static let shared = Adapter()
    struct Adapter: Sendable {
        func cheapCredentialStamp(for id: String) -> UInt64 {
            fatalError("unexpected default credential cache access in legacy OAuth fixture")
        }
    }
}
''')
    sources = ['WorkBuddyRegion.swift', 'WorkBuddyCreditSummary.swift', 'WorkBuddyCheckInEngine.swift', 'WorkBuddyOAuthCredentialGate.swift',
               'WorkBuddyChinaOAuthFlow.swift', 'WorkBuddyChinaOAuthManager.swift', 'WorkBuddyCheckInOAuthError.swift']
    subprocess.run([compiler, '-swift-version', '5', '-parse-as-library',
                    *[str(WB / name) for name in sources], str(cache_stub), str(ROOT / 'scripts/workbuddy-oauth-tests/main.swift'),
                    '-o', str(binary)], check=True, timeout=180)
    subprocess.run([str(binary)], check=True, timeout=90)
