#!/usr/bin/env python3
"""Offline checks. Python reference tests are NOT Swift runtime tests."""
from pathlib import Path
import hashlib
import json
import re
import shutil
import subprocess
import tempfile
import unittest

import argparse
PARSER = argparse.ArgumentParser()
PARSER.add_argument('--require-swift', action='store_true')
ARGS, UNITTEST_ARGS = PARSER.parse_known_args()
ROOT = Path(__file__).resolve().parents[1]
BASE = '53b769786595bb15dde08656abd8606fa9da0364'
SOURCE = ROOT / 'src/ios'
FILES = ['src/ios/' + p for p in [
    'Providers/LLMError.swift', 'Providers/OpenAI/OpenAIProvider.swift',
    'Providers/LLMProviderFactory.swift', 'Agent/Chat/AIChatViewModel+Compaction.swift']]
OLD = {p: subprocess.check_output(['git', 'show', BASE + ':' + p], cwd=ROOT, text=True) for p in FILES}
NEW = {p: (ROOT / p).read_text() for p in FILES}
ERROR = NEW['src/ios/Providers/LLMError.swift']
OPENAI = NEW['src/ios/Providers/OpenAI/OpenAIProvider.swift']
FACTORY = NEW['src/ios/Providers/LLMProviderFactory.swift']
COMPACT = NEW['src/ios/Agent/Chat/AIChatViewModel+Compaction.swift']
HELPER = OPENAI[OPENAI.index('    /// Only code / error.code'):OPENAI.index('    func mapHTTPError(')]
MAPPER = OPENAI[OPENAI.index('    func mapHTTPError('):OPENAI.rfind('\n}')]
FIXTURES = [
    ('{"code":42901}', 42901), ('{"code":"42902"}', 42902),
    ('{"error":{"code":42903}}', 42903), ('{"error":{"code":"42904"}}', 42904),
    ('{"code":0}', 0), ('{"code":999999999}', 999999999),
    ('{"code":"00042"}', 42), ('{"code":7,"error":{"code":8}}', 7),
    ('{"code":null,"error":{"code":8}}', None),
    ('{"code":"bad","error":{"code":8}}', None),
    ('{"code":true}', None), ('{"code":false}', None), ('{"code":1.25}', None),
    ('{"code":-1}', None), ('{"code":1000000000}', None),
    ('{"code":"1000000000"}', None), ('{"code":"-1"}', None),
    ('{"code":"+42"}', None), ('{"code":" 42"}', None), ('{"code":"42 "}', None),
    ('{"code":"4.2"}', None), ('{"code":"4e2"}', None),
    ('{"code":"４２"}', None), ('{"code":"٤٢"}', None),
    ('{"code":""}', None), ('{"code":[]}', None), ('{"code":{}}', None),
    ('{"error":"42901"}', None), ('{"message":"code=42901"}', None),
    ('{"data":{"code":42901}}', None), ('[{"code":42901}]', None),
    ('data: {"code":42901}', None), ('not-json', None), ('', None),
    ('{"code":42905,"message":"SYNTHETIC_SECRET","prompt":"SYNTHETIC_PROMPT"}', 42905),
    ('{"code":1,"padding":"' + 'x' * 16361 + '"}', 1),
    ('{"code":1,"padding":"' + 'x' * 16362 + '"}', None),
]


def reference_code(body):
    if len(body.encode()) > 16384:
        return None
    try:
        obj = json.loads(body)
    except (ValueError, RecursionError):
        return None
    if not isinstance(obj, dict):
        return None
    nested = obj.get('error')
    value = obj['code'] if 'code' in obj else (nested.get('code') if isinstance(nested, dict) else None)
    if type(value) is int:
        digits = str(value)
    elif isinstance(value, str):
        digits = value
    else:
        return None
    return int(digits) if re.fullmatch(r'[0-9]{1,9}', digits) else None


class DiagnosticsTests(unittest.TestCase):
    def test_01_hashes_apply_and_reverse(self):
        patch_text = subprocess.check_output(['git', 'diff', BASE, '--', *FILES], cwd=ROOT, text=True)
        self.assertTrue(patch_text)
        with tempfile.TemporaryDirectory() as d:
            patch = str(Path(d) / 'diagnostics.patch')
            Path(patch).write_text(patch_text)
            for p in FILES:
                target = Path(d) / p
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(OLD[p])
            subprocess.run(['git', 'apply', '--check', patch], cwd=d, check=True)
            subprocess.run(['git', 'apply', patch], cwd=d, check=True)
            for p in FILES:
                self.assertEqual((Path(d) / p).read_text(), NEW[p])
            subprocess.run(['git', 'apply', '--reverse', patch], cwd=d, check=True)
            for p in FILES:
                self.assertEqual((Path(d) / p).read_text(), OLD[p])

    def test_02_http_and_sse_isolation(self):
        # [T-raccoon-risk-control] The Raccoon-only branches must stay gated on
        # `isRaccoonProvider`; every other provider keeps the legacy mapping.
        self.assertEqual(OPENAI.count('throw mapHTTPError('), 5)
        self.assertIn('func mapHTTPError(statusCode: Int, body: String)', MAPPER)
        self.assertNotIn('header', MAPPER.lower())
        legacy = MAPPER.split('return .rateLimited', 1)[1]
        self.assertNotIn('raccoon', legacy.split('// Transient server errors', 1)[0].lower())
        # Removing the two Raccoon-only guards restores the legacy branch shape.
        stripped = MAPPER
        start = stripped.index('            if isRaccoonProvider {')
        end = stripped.index('            return .rateLimited', start)
        stripped = stripped[:start] + stripped[end:]
        self.assertIn('if statusCode == 429 {\n            return .rateLimited\n        }', stripped)
        self.assertNotIn('raccoon', stripped.lower())

    def test_03_provider_route(self):
        self.assertEqual(FACTORY.count('provider.isRaccoonProvider = true'), 1)
        builder = FACTORY.split('static func makeRaccoonProvider(', 1)[1].split('    /// AutoClaw', 1)[0]
        self.assertIn('provider.isRaccoonProvider = true', builder)
        self.assertIn('instance.effectiveCustomBaseURL ?? RaccoonOAuthFlow.llmBase', builder)
        self.assertGreater(builder.index('provider.isRaccoonProvider = true'), builder.index('provider.appendV1Suffix = false'))
        self.assertNotIn('model', HELPER)
        self.assertNotIn('URL', HELPER)
        for p in ['Providers/LLMProviderFactory.swift', 'Agent/Chat/AIChatViewModel+ProviderFactory.swift']:
            text = (SOURCE / p).read_text()
            self.assertRegex(text, r'case \.raccoon:\s+return [^\n]*makeRaccoonProvider\(')

    def test_04_error_contract_and_switches(self):
        self.assertIn('case raccoonRateLimited(code: Int?)', ERROR)
        self.assertIn('"Raccoon rate limited code=\\(code.map { String($0) } ?? "unknown")"', ERROR)
        self.assertIn('case .rateLimited, .raccoonRateLimited: return "Rate limited"', ERROR)
        retry = ERROR.split('var isRetryable:', 1)[1].split('var fallbackReason:', 1)[0]
        self.assertRegex(retry, r'case [^:]*\.raccoonRateLimited[^:]*:\s+return false')
        fallback = ERROR.split('var isFallbackable:', 1)[1].split('var httpStatusCode:', 1)[0]
        self.assertRegex(fallback, r'\.raccoonRateLimited[^:]*:\s*(//[^\n]*\n\s*)*return true')
        self.assertEqual(ERROR.count('switch self {'), 4)
        self.assertEqual(ERROR.count('case .raccoonRateLimited(let code):'), 1)
        self.assertIn('case .rateLimited, .raccoonRateLimited, .accountRestricted, .invalidAPIKey:', COMPACT)
        self.assertEqual(
            COMPACT.replace('.rateLimited, .raccoonRateLimited, .accountRestricted, .invalidAPIKey:',
                            '.rateLimited, .invalidAPIKey:'),
            OLD['src/ios/Agent/Chat/AIChatViewModel+Compaction.swift'])

    def test_05_parser_privacy_static(self):
        for fragment in ['body.utf8.count <= 16_384', 'CFGetTypeID(number) != CFBooleanGetTypeID()',
                         '(1...9).contains(digits.utf8.count)', 'digits.utf8.allSatisfy({ (48...57).contains($0) })',
                         'return Int(digits)', 'json["code"] ?? (json["error"] as? [String: Any])?["code"]']:
            self.assertIn(fragment, HELPER)
        self.assertNotRegex(HELPER, r'logger\.|print\(|NSLog|\["(?:message|prompt|token|headers)"\]')
        self.assertNotRegex(ERROR.split('case raccoonRateLimited', 1)[1].split('\n', 1)[0], r'String|Data|Error|Header')

    def test_06_reference_fixtures(self):
        for body, expected in FIXTURES:
            with self.subTest(case=FIXTURES.index((body, expected))):
                self.assertEqual(reference_code(body), expected)

    def test_07_reference_provider_matrix(self):
        # Independent reference model, not execution of Swift.
        for raccoon in (True, False):
            for status in (200, 400, 401, 403, 429, 500, 503):
                for body, expected in FIXTURES:
                    result = ('raccoon', reference_code(body)) if raccoon and status == 429 else ('legacy', None)
                    self.assertEqual(result[0] == 'raccoon', raccoon and status == 429)
                    if result[0] == 'raccoon':
                        self.assertEqual(result[1], expected)
                        self.assertNotIn('SYNTHETIC_SECRET', 'Raccoon rate limited code=' + str(result[1]))

    def test_08_actual_swift_if_available(self):
        swift = shutil.which('swiftc')
        if not swift:
            if ARGS.require_swift:
                self.fail('swiftc required: runtime tests may not skip in CI')
            self.skipTest('swiftc not installed; no Swift compile/runtime claim')
        cases = ',\n'.join('(' + json.dumps(b, ensure_ascii=False) + ', ' + ('nil' if c is None else str(c)) + ')' for b, c in FIXTURES)
        gate = (SOURCE / 'Providers/Raccoon/RaccoonAccountGate.swift').read_text()
        gate = gate.replace(': @unchecked Sendable', '')
        code = (ERROR + '\nimport CoreFoundation\n'
                'final class Probe {\nvar isRaccoonProvider = false\n'
                'var raccoonInstanceId: String?\n'
                + HELPER + MAPPER + '\n}\n' + gate + '\n')
        old_openai = OLD['src/ios/Providers/OpenAI/OpenAIProvider.swift']
        old_mapper = old_openai[old_openai.index('    func mapHTTPError('):old_openai.rfind('\n}')]
        segment = COMPACT[COMPACT.index('    static func isSegmentRetryableError('):COMPACT.index('    // MARK: - [T-ios-compact-model-fallback]')]
        code += 'final class LegacyProbe {\n' + old_mapper + '\n}\n'
        code += 'enum CompactionProbe {\n' + segment + '\n}\n'
        code += 'let cases: [(String, Int?)] = [\n' + cases + '\n]\nlet p = Probe()\n'
        code += '''for (body, expected) in cases {
    p.isRaccoonProvider = false
    guard case .rateLimited = p.mapHTTPError(statusCode: 429, body: body) else { fatalError("provider isolation") }
    p.isRaccoonProvider = true
    let error = p.mapHTTPError(statusCode: 429, body: body)
    guard case .raccoonRateLimited(let code) = error, code == expected else { fatalError("code") }
    precondition(error.errorDescription == "Raccoon rate limited code=\\(expected.map { String($0) } ?? "unknown")")
    precondition(!error.isRetryable && error.isFallbackable && error.fallbackReason == "Rate limited")
}
precondition(!CompactionProbe.isSegmentRetryableError(LLMError.raccoonRateLimited(code: 42)))
precondition(!CompactionProbe.isSegmentRetryableError(LLMError.raccoonRateLimited(code: nil)))
let legacy = LegacyProbe()
var checks = 0
for raccoon in [false, true] {
    p.isRaccoonProvider = raccoon
    for status in [200, 400, 401, 402, 403, 408, 429, 500, 502, 503, 504, 529] {
        for (body, _) in cases {
            let actual = p.mapHTTPError(statusCode: status, body: body)
            if !(raccoon && status == 429) {
                let expected = legacy.mapHTTPError(statusCode: status, body: body)
                precondition(actual.errorDescription == expected.errorDescription)
                precondition(actual.isRetryable == expected.isRetryable)
                precondition(actual.isFallbackable == expected.isFallbackable)
                precondition(actual.httpStatusCode == expected.httpStatusCode)
                precondition(actual.isServerCapacityTransient == expected.isServerCapacityTransient)
            }
            checks += 1
        }
    }
}
print("Swift fixtures passed: \\(cases.count) parser/privacy cases, \\(checks) provider/status cases, 2 actual compaction checks")
'''
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'probe.swift'
            path.write_text(code)
            binary = Path(d) / 'probe'
            subprocess.run([swift, '-swift-version', '5', str(path), '-o', str(binary)], check=True, timeout=120)
            subprocess.run([str(binary)], check=True, timeout=60)


if __name__ == '__main__':
    print(f'Reference fixtures: {len(FIXTURES)}; provider/status reference combinations: {len(FIXTURES) * 14}', flush=True)
    unittest.main(argv=[__file__, *UNITTEST_ARGS], verbosity=2)
