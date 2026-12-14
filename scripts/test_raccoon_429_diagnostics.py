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
from unittest.mock import patch

import argparse
PARSER = argparse.ArgumentParser(description=__doc__)
MODE = PARSER.add_mutually_exclusive_group()
MODE.add_argument('--require-swift', action='store_true',
                  help='fail rather than skip Swift runtime checks; requires real baseline history')
MODE.add_argument('--static-only', action='store_true',
                  help='explicitly skip historical patch round-trip and Swift execution')
ARGS, UNITTEST_ARGS = PARSER.parse_known_args()
ROOT = Path(__file__).resolve().parents[1]
BASE = '53b769786595bb15dde08656abd8606fa9da0364'
SOURCE = ROOT / 'src/ios'
FILES = ['src/ios/' + p for p in [
    'Providers/LLMError.swift', 'Providers/OpenAI/OpenAIProvider.swift',
    'Providers/LLMProviderFactory.swift', 'Agent/Chat/AIChatViewModel+Compaction.swift']]
# Load real git history only in checks that need it. Static-only mode must not
# synthesize an old mapper or silently substitute HEAD for the historical base.
def historical_sources(test):
    result = {}
    for path in FILES:
        old = subprocess.run(['git', 'show', BASE + ':' + path], cwd=ROOT,
                             text=True, capture_output=True)
        if old.returncode:
            test.fail(f'real historical baseline {BASE}:{path} unavailable; '
                      'restore real history externally, or use --static-only '
                      '(no historical/Swift claim)')
        result[path] = old.stdout
    return result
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


# Bounded executable contract, NOT a snapshot of the compaction file. The only
# ignored differences inside this function are comments and whitespace; token
# comparison preserves operators, branch order, cases, casts and return values.
SEGMENT_SIGNATURE = '    static func isSegmentRetryableError(_ error: Error) -> Bool {'
SEGMENT_END = '    // MARK: - [T-ios-compact-model-fallback] Model fallback for compaction'
SEGMENT_CONTRACT = '''
    static func isSegmentRetryableError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let llm = error as? LLMError {
            switch llm {
            case .cancelled, .networkError:
                return false
            case .rateLimited, .raccoonRateLimited, .accountRestricted, .invalidAPIKey:
                return false
            case .transientError:
                return false
            default:
                return true
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return false
        }
        return true
    }
'''


def segment_source(source):
    if source.count(SEGMENT_SIGNATURE) != 1 or source.count(SEGMENT_END) != 1:
        raise AssertionError('compaction classifier boundaries must be unique')
    start = source.index(SEGMENT_SIGNATURE)
    end = source.index(SEGMENT_END)
    if end <= start:
        raise AssertionError('compaction classifier boundary order')
    return source[start:end]


def swift_contract_tokens(source):
    # This bounded function has no string literals; do not apply this small
    # comment normalizer to arbitrary Swift files or bodies containing strings.
    source = re.sub(r'/\*.*?\*/|//[^\n]*', '', source, flags=re.S)
    return re.findall(r'[A-Za-z_][A-Za-z_0-9]*|[0-9]+|[^\s]', source)


class DiagnosticsTests(unittest.TestCase):
    def test_01_hashes_apply_and_reverse(self):
        if ARGS.static_only:
            self.skipTest('explicit static-only: no historical patch round-trip claim')
        OLD = historical_sources(self)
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
        self.assertIn('func mapHTTPError(statusCode: Int, body: String, response: URLResponse? = nil)', MAPPER)
        self.assertEqual(OPENAI.count('body: errorBody, response: response)'), 2)
        self.assertNotIn('header', MAPPER.lower())
        self.assertIn('if statusCode == 401 || statusCode == 403 { return .invalidAPIKey(', MAPPER)
        gate = 'if statusCode == 429, isRaccoonProvider {'
        legacy = 'if statusCode == 429 { return .rateLimited(.from(response: response, body: body)) }'
        self.assertEqual(MAPPER.count(gate), 1)
        self.assertEqual(MAPPER.count(legacy), 1)
        before, branch = MAPPER.split(gate)
        branch, after = branch.split('\n        }', 1)
        self.assertIn('return .invalidAPIKey(', before)
        self.assertTrue(after.lstrip().startswith(legacy))
        self.assertNotIn('raccoon', (before + after).lower())
        self.assertEqual(MAPPER.count('return .rateLimited'), 1)
        self.assertNotRegex(branch, r'response|\.from\(|logger\.|print\(')
        self.assertTrue(branch.rstrip().endswith('return .raccoonRateLimited(code: Self.raccoonRateLimitCode(from: body))'))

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
        self.assertEqual(ERROR.count('switch self {'), 5)
        cause = ERROR.split('var causeText:', 1)[1].split('\n    }', 1)[0]
        self.assertIn('switch self {', cause)
        self.assertIn('default: return errorDescription', cause)
        self.assertNotIn('.raccoonRateLimited', cause)
        self.assertEqual(ERROR.count('case .raccoonRateLimited(let code):'), 1)
        self.assertEqual(swift_contract_tokens(segment_source(COMPACT)),
                         swift_contract_tokens(SEGMENT_CONTRACT),
                         'compaction error classification/branch contract changed')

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
        if ARGS.static_only:
            self.skipTest('explicit static-only: no Swift compile/runtime claim')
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
        OLD = historical_sources(self)
        old_openai = OLD['src/ios/Providers/OpenAI/OpenAIProvider.swift']
        old_mapper = old_openai[old_openai.index('    func mapHTTPError('):old_openai.rfind('\n}')]
        segment = segment_source(COMPACT)
        # Keep the historical unit case and its mapper together, rather than
        # compiling `.rateLimited` against the new associated-value case.
        old_error = OLD['src/ios/Providers/LLMError.swift'].replace('LLMError', 'LegacyError')
        code += '\nfunc AppLocalized(_ key: String, comment: String) -> String { key }\n'
        code += old_error + '\nfinal class LegacyProbe {\n' + old_mapper.replace('LLMError', 'LegacyError') + '\n}\n'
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
                if status == 429 {
                    guard case .rateLimited = expected, case .rateLimited(let info) = actual else { fatalError("legacy throttle") }
                    precondition(info == RateLimitInfo.from(response: nil, body: body))
                    precondition(actual.errorDescription == expected.errorDescription! + " (HTTP 429" + (info.detail.map { ": " + $0 } ?? "") + ")")
                } else {
                    precondition(actual.errorDescription == expected.errorDescription)
                }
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


    def test_09_static_negative_controls(self):
        # Mutate in-memory inputs to the SAME production-source assertions.
        # No production file edits, fake git commits, Swift execution or network.
        controls = []
        for case in ['cancelled', 'networkError', 'rateLimited', 'raccoonRateLimited',
                     'accountRestricted', 'invalidAPIKey']:
            before = '.' + case + ',' if '.' + case + ',' in SEGMENT_CONTRACT else ', .' + case
            self.assertEqual(SEGMENT_CONTRACT.count(before), 1, case)
            controls.append((f'compact-drop-{case}', 'COMPACT',
                             SEGMENT_CONTRACT.replace(before, '', 1),
                             'test_04_error_contract_and_switches'))
        for name, before, after in [
            ('cancel-retries', 'if error is CancellationError { return false }',
             'if error is CancellationError { return true }'),
            ('network-retries', 'case .cancelled, .networkError:\n                return false',
             'case .cancelled, .networkError:\n                return true'),
            ('quota-auth-retries', 'case .rateLimited, .raccoonRateLimited, .accountRestricted, .invalidAPIKey:\n                return false',
             'case .rateLimited, .raccoonRateLimited, .accountRestricted, .invalidAPIKey:\n                return true'),
            ('transient-retries', 'case .transientError:\n                return false',
             'case .transientError:\n                return true'),
            ('provider-error-no-split', 'default:\n                return true',
             'default:\n                return false'),
            ('url-error-retries', 'if ns.domain == NSURLErrorDomain {\n            return false',
             'if ns.domain == NSURLErrorDomain {\n            return true'),
            ('unknown-error-no-split', '        return true\n    }', '        return false\n    }'),
            ('hidden-raccoon-case', '.raccoonRateLimited,', '/* .raccoonRateLimited, */'),
        ]:
            self.assertEqual(SEGMENT_CONTRACT.count(before), 1, name)
            controls.append(('compact-' + name, 'COMPACT',
                             SEGMENT_CONTRACT.replace(before, after, 1),
                             'test_04_error_contract_and_switches'))
        for name, key, before, after, method in [
            ('auth-is-not-throttle', 'MAPPER', 'return .invalidAPIKey(', 'return .rateLimited(', 'test_02_http_and_sse_isolation'),
            ('provider-gate-required', 'MAPPER', 'if statusCode == 429, isRaccoonProvider {', 'if statusCode == 429 {', 'test_02_http_and_sse_isolation'),
            ('429-only', 'MAPPER', 'if statusCode == 429,', 'if statusCode == 403,', 'test_02_http_and_sse_isolation'),
            ('legacy-status', 'MAPPER', 'if statusCode == 429 {', 'if statusCode == 403 {', 'test_02_http_and_sse_isolation'),
            ('legacy-still-throttle', 'MAPPER', 'return .rateLimited', 'return .invalidAPIKey', 'test_02_http_and_sse_isolation'),
            ('raccoon-still-typed', 'MAPPER', 'return .raccoonRateLimited(', 'return .invalidAPIKey(', 'test_02_http_and_sse_isolation'),
            ('factory-gate-required', 'FACTORY', 'provider.isRaccoonProvider = true', 'provider.isRaccoonProvider = false', 'test_03_provider_route'),
            ('bounded-body', 'HELPER', 'body.utf8.count <= 16_384', 'body.utf8.count <= 32_768', 'test_05_parser_privacy_static'),
            ('reject-bool', 'HELPER', 'CFGetTypeID(number) != CFBooleanGetTypeID()', 'true', 'test_05_parser_privacy_static'),
            ('no-private-message', 'HELPER', 'return Int(digits)', 'return json["message"] as? Int', 'test_05_parser_privacy_static'),
            ('no-body-logging', 'HELPER', 'return Int(digits)', 'print(body); return Int(digits)', 'test_05_parser_privacy_static'),
        ]:
            source = globals()[key]
            self.assertEqual(source.count(before), 2 if name == 'bounded-body' else 1, name)
            controls.append((name, key, source.replace(before, after), method))
        for name, key, mutant, method in controls:
            if key == 'COMPACT':
                mutant = COMPACT.replace(segment_source(COMPACT), mutant + '\n')
            with self.subTest(negative=name), patch.dict(globals(), {key: mutant}):
                with self.assertRaises(AssertionError, msg=name):
                    getattr(DiagnosticsTests(method), method)()
        print(f'STATIC-ONLY negative controls rejected: {len(controls)}', flush=True)

    def test_10_contract_scope_positive_controls(self):
        # Unrelated count-budget/helpers may evolve; only this classifier is
        # frozen. Comments/formatting do not change its executable contract.
        for candidate in [
            'private func unrelatedBudgetHelper() -> Int { return 123 }\n' + COMPACT,
            COMPACT.replace(segment_source(COMPACT),
                            SEGMENT_CONTRACT.replace('switch llm {', 'switch llm { // harmless comment') + '\n'),
        ]:
            with self.subTest(scope='unrelated helper or formatting'), patch.dict(globals(), {'COMPACT': candidate}):
                self.test_04_error_contract_and_switches()


if __name__ == '__main__':
    print(f'Reference fixtures: {len(FIXTURES)}; provider/status reference combinations: {len(FIXTURES) * 14}', flush=True)
    unittest.main(argv=[__file__, *UNITTEST_ARGS], verbosity=2)
