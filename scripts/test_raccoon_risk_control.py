#!/usr/bin/env python3
"""Offline checks for the Raccoon (小浣熊) account-restriction fix.

Python reference tests are NOT Swift runtime tests. `--require-swift` makes the
runtime half mandatory (CI), because a static-only run may not claim the Swift
behaviour was executed.
"""
from pathlib import Path
import argparse
import json
import re
import shutil
import subprocess
import tempfile
import unittest

PARSER = argparse.ArgumentParser()
PARSER.add_argument('--require-swift', action='store_true')
ARGS, UNITTEST_ARGS = PARSER.parse_known_args()

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'src/ios'
ERROR = (SOURCE / 'Providers/LLMError.swift').read_text()
OPENAI = (SOURCE / 'Providers/OpenAI/OpenAIProvider.swift').read_text()
FACTORY = (SOURCE / 'Providers/LLMProviderFactory.swift').read_text()
GATE = (SOURCE / 'Providers/Raccoon/RaccoonAccountGate.swift').read_text()
IDENT = (SOURCE / 'Providers/Raccoon/RaccoonDeviceIdentity.swift').read_text()
OPTIMIZER = (SOURCE / 'Agent/Chat/ChatOptimizer.swift').read_text()
COMPACT = (SOURCE / 'Agent/Chat/AIChatViewModel+Compaction.swift').read_text()

#: The vendor's own wording for a 200109 ban, as seen on the wire.
RESTRICTED_BODY = (
    '{"code":200109,"message":"商汤小浣熊: 检测到异常调用或非官方客户端访问，'
    '账号已临时限制使用，限制将在几小时后自动解除，期间不支持提前恢复",'
    '"type":"rate_limit_error"}'
)
#: The 200108 variant (no "非官方客户端" phrase).
SUSPICIOUS_BODY = (
    '{"code":200108,"message":"系统检测到当前账号存在异常调用，模型调用功能已暂时受限"}'
)
#: A real throttle: must stay a throttle.
THROTTLE_BODY = '{"error":{"code":"user_model_rate_limited","message":"请求频率超限"}}'


def reference_restriction_code(body: str):
    """Independent model of `OpenAIProvider.raccoonRestrictionCode`."""
    if len(body.encode()) > 16384:
        return None
    try:
        obj = json.loads(body)
    except (ValueError, RecursionError):
        obj = None
    if isinstance(obj, dict):
        nested = obj.get('error')
        value = obj['code'] if 'code' in obj else (
            nested.get('code') if isinstance(nested, dict) else None)
        if type(value) is int and value in (200108, 200109):
            return value
        if isinstance(value, str) and value.isdigit() and int(value) in (200108, 200109):
            return int(value)
    if '非官方客户端' in body:
        return 200109
    if '检测到异常调用' in body or '存在异常调用' in body:
        return 200108
    return None


class RiskControlTests(unittest.TestCase):
    def test_01_reference_fixtures(self):
        cases = [
            (RESTRICTED_BODY, 200109),
            (SUSPICIOUS_BODY, 200108),
            (THROTTLE_BODY, None),
            ('{"code":"200109"}', 200109),
            ('{"error":{"code":200108}}', 200108),
            ('{"code":200103}', None),                    # real rate limit code
            ('{"code":0}', None),
            ('', None),
            ('not-json', None),
            ('{"code":200109,"padding":"' + 'x' * 16400 + '"}', None),  # over 16 KiB
            ('{"code":1,"message":"用户说：检测到异常调用"}', 200108),   # phrase fallback
            ('{"code":1,"padding":"' + 'y' * 16384 + '"}', None),       # exactly over
        ]
        for body, expected in cases:
            with self.subTest(body=body[:40]):
                self.assertEqual(reference_restriction_code(body), expected)

    def test_02_error_case_is_not_a_throttle(self):
        self.assertIn('case accountRestricted(code: Int?, retryAfter: TimeInterval?)', ERROR)
        # Not retryable, and not mapped to the rate-limit wording.
        retry = ERROR.split('var isRetryable:', 1)[1].split('var fallbackReason:', 1)[0]
        self.assertRegex(retry, r'\.accountRestricted')
        self.assertIn('"Account restricted', ERROR)
        self.assertNotIn('Account restricted — please try again', ERROR)

    def test_03_not_retried_anywhere(self):
        # The ban is extended by retrying, so no path may treat it as retryable.
        compact = COMPACT.split('static func isSegmentRetryableError', 1)[1][:1200]
        self.assertIn('.accountRestricted', compact)
        self.assertIn('restricted', OPTIMIZER.split('private static func isThrottle', 1)[1][:900])

    def test_04_gate_is_consulted_before_the_request(self):
        token_fn = OPENAI.split('private func getToken() async throws -> String {', 1)[1][:800]
        self.assertIn('RaccoonAccountGate.shared.remaining', token_fn)
        self.assertIn('throw LLMError.accountRestricted', token_fn)
        # And released only on a real 2xx.
        self.assertEqual(OPENAI.count('RaccoonAccountGate.shared.clear(instanceId:'), 2)

    def test_05_classified_before_throttle(self):
        mapper = OPENAI.split('func mapHTTPError(statusCode: Int, body: String, response: URLResponse? = nil) -> LLMError {', 1)[1].split('\n    }', 1)[0]
        gate = 'if statusCode == 429, isRaccoonProvider {'
        self.assertIn(gate, mapper)
        restricted = mapper.split(gate, 1)[1].split('\n        }', 1)[0]
        self.assertIn('if let code = Self.raccoonRestrictionCode(from: body)', restricted)
        self.assertIn('RaccoonAccountGate.shared.block', restricted)
        self.assertEqual(restricted.count('return .accountRestricted('), 2)
        self.assertLess(restricted.index('raccoonRestrictionCode'), restricted.index('RaccoonAccountGate.shared.block'))
        self.assertLess(restricted.rindex('return .accountRestricted('), restricted.index('return .raccoonRateLimited('))
        self.assertLess(mapper.index('return .raccoonRateLimited('), mapper.index('return .rateLimited('))

    def test_06_device_headers(self):
        # The chat request must announce the device the session was bound to.
        self.assertIn('X-Client-Device-ID', IDENT)
        self.assertIn('X-Client-Version', IDENT)
        self.assertIn('X-Client-Platform', IDENT)
        builder = FACTORY.split('static func makeRaccoonProvider(', 1)[1].split('    /// AutoClaw', 1)[0]
        self.assertIn('RaccoonDeviceIdentity.clientHeaders', builder)
        self.assertIn('RaccoonDeviceIdentity.deviceID', builder)
        # The old hardcoded platform must be gone, or chat and bind disagree.
        self.assertNotIn('"X-Client-Platform": "desktop-windows"', builder)

    def test_07_device_id_is_stable_and_bounded(self):
        self.assertIn('SHA256.hash', IDENT)
        self.assertIn('raccoon-device:', IDENT)
        # 56 characters: dev + 16 + '-' + 36. Bind rejects > 64.
        self.assertIn('String(t[0..<16])', IDENT)

    def test_08_gate_windows(self):
        self.assertIn('static let restrictedFloor: TimeInterval = 4 * 3600', GATE)
        self.assertIn('static let suspiciousFloor: TimeInterval = 12 * 3600', GATE)
        self.assertIn('riskControlCodes: Set<Int> = [200108, 200109]', GATE)
        self.assertIn('if let existing = blockedUntil[instanceId], existing >= until { return }', GATE)

    def test_09_device_binding_is_once_and_safe(self):
        binding = (SOURCE / 'Providers/Raccoon/RaccoonDeviceBinding.swift').read_text()
        # Bind only when the upstream itself says unbound — never on suspicious.
        self.assertIn('guard current.state == .unbound else { return derived }', binding)
        self.assertIn('rawState == "suspicious"', binding)
        # Upstream contract fields that are easy to get wrong.
        self.assertIn('"client_device_id_source": "web"', binding)
        self.assertIn('"push_permission": "denied"', binding)
        # Exactly one bind call site, and it is not retried.
        self.assertEqual(binding.count('origin + bindPath'), 1)
        self.assertNotIn('for _ in 0..<', binding)
        # Wired into sign-in only.
        manager = (SOURCE / 'Providers/Raccoon/RaccoonOAuthManager.swift').read_text()
        self.assertIn('RaccoonDeviceBinding.bindIfNeeded', manager)

    def test_10_actual_swift_if_available(self):
        swift = shutil.which('swiftc')
        if not swift:
            if ARGS.require_swift:
                self.fail('swiftc required: runtime tests may not skip in CI')
            self.skipTest('swiftc not installed; no Swift compile/runtime claim')
        code = (
            'import Foundation\nimport CryptoKit\n'
            + GATE.replace(': @unchecked Sendable', '')
            + '\n' + IDENT + '\n'
            + 'let g = RaccoonAccountGate.shared\n'
            + 'precondition(g.remaining(instanceId: "a") == nil)\n'
            + 'g.block(instanceId: "a", code: 200109, retryAfter: nil)\n'
            + 'let r = g.remaining(instanceId: "a")\n'
            + 'precondition(r != nil && r! > 3.9 * 3600 && r! <= 4.0 * 3600)\n'
            + 'g.block(instanceId: "a", code: 200108, retryAfter: nil)\n'
            + 'precondition(g.remaining(instanceId: "a")! > 11.9 * 3600)\n'
            + 'g.block(instanceId: "a", code: 200109, retryAfter: nil)\n'
            + 'precondition(g.remaining(instanceId: "a")! > 11.9 * 3600, "shorter window must not shorten")\n'
            + 'g.clear(instanceId: "a")\n'
            + 'precondition(g.remaining(instanceId: "a") == nil)\n'
            + 'precondition(g.remaining(instanceId: "b") == nil)\n'
            + 'let d1 = RaccoonDeviceIdentity.deviceID(userID: "uid-123")\n'
            + 'let d2 = RaccoonDeviceIdentity.deviceID(userID: "uid-123")\n'
            + 'let d3 = RaccoonDeviceIdentity.deviceID(userID: "uid-999")\n'
            + 'precondition(d1 == d2, "device id must be stable")\n'
            + 'precondition(d1 != d3, "device id must differ per account")\n'
            + 'precondition(d1.count <= 64 && d1.count == 56, "bind rejects > 64: \\(d1.count)")\n'
            + 'precondition(d1.hasPrefix("dev"), d1)\n'
            + 'precondition(RaccoonDeviceIdentity.clientHeaders(deviceID: "").isEmpty)\n'
            + 'let h = RaccoonDeviceIdentity.clientHeaders(deviceID: d1)\n'
            + 'precondition(h["X-Client-Device-ID"] == d1)\n'
            + 'precondition(h["X-Client-Platform"] == "desktop-windows")\n'
            + 'print("Swift gate/identity checks passed")\n'
        )
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'probe.swift'
            path.write_text(code)
            binary = Path(d) / 'probe'
            subprocess.run([swift, '-swift-version', '5', str(path), '-o', str(binary)],
                           check=True, timeout=180)
            subprocess.run([str(binary)], check=True, timeout=60)


if __name__ == '__main__':
    print('Raccoon risk-control checks', flush=True)
    unittest.main(argv=[__file__, *UNITTEST_ARGS], verbosity=2)
