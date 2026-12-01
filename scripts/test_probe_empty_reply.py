#!/usr/bin/env python3
"""Offline checks for the probe ("quick test / speed test") empty-reply fix.

Python reference tests are NOT Swift runtime tests. `--require-swift` makes the
runtime half mandatory (CI).
"""
from pathlib import Path
import argparse
import shutil
import subprocess
import tempfile
import unittest

PARSER = argparse.ArgumentParser()
PARSER.add_argument('--require-swift', action='store_true')
ARGS, UNITTEST_ARGS = PARSER.parse_known_args()

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / 'src/ios'
OPENAI = (SRC / 'Providers/OpenAI/OpenAIProvider.swift').read_text()
FACTORY = (SRC / 'Providers/LLMProviderFactory.swift').read_text()
OPTIMIZER = (SRC / 'Agent/Chat/ChatOptimizer.swift').read_text()
QUICK = (SRC / 'Views/Providers/ModelQuickTestSheet.swift').read_text()
PICKER = (SRC / 'Views/Providers/UnifiedModelPicker.swift').read_text()


def reference_probe_off_effort(declared):
    """Independent model of `OpenAIProvider.probeOffEffort()`."""
    tiers = declared or []
    if 'none' in tiers:
        return 'none'
    if 'minimal' in tiers:
        return 'minimal'
    return 'none' if not tiers else None


class ProbeEmptyReplyTests(unittest.TestCase):
    def test_01_reference_off_effort(self):
        cases = [
            (['none', 'high'], 'none'),                      # 腾讯云 hy4
            (['minimal', 'high'], 'minimal'),                # Ark style
            (['low', 'high', 'max'], None),                  # kimi-k3.1-pro: no off tier
            (['high', 'max'], None),                         # glm-5.2: no off tier
            (['none', 'low', 'high', 'max'], 'none'),        # deepseek-v4-pro-0813
            ([], 'none'),                                     # no declaration
            (None, 'none'),
        ]
        for declared, expected in cases:
            with self.subTest(declared=declared):
                self.assertEqual(reference_probe_off_effort(declared), expected)

    def test_02_probe_off_effort_source(self):
        body = OPENAI.split('func probeOffEffort() -> String? {', 1)[1].split('\n    }', 1)[0]
        self.assertIn('declared.contains("none")', body)
        self.assertIn('declared.contains("minimal")', body)
        # Must NOT clamp up to a reasoning tier: that would invert "off".
        self.assertNotIn('"low")', body)
        self.assertIn('declared.isEmpty ? "none" : nil', body)

    def test_03_flag_is_probe_only(self):
        # The flag defaults off, so no real chat turn can inherit it.
        self.assertIn('var probeThinkingOffRequested = false', OPENAI)
        # Only the probe factory sets it.
        self.assertEqual(FACTORY.count('probeThinkingOffRequested = true'), 1)
        # And only probe call sites use that factory.
        self.assertEqual(QUICK.count('makeProbeProvider('), 1)
        self.assertEqual(OPTIMIZER.count('makeProbeProvider('), 1)

    def test_04_body_injection_is_guarded(self):
        seg = OPENAI.split('if probeThinkingOffRequested, body["reasoning_effort"] == nil {', 1)
        self.assertEqual(len(seg), 2, 'injection guard missing')
        # Injected before the passthrough merge so an explicit body still wins.
        self.assertLess(OPENAI.index('if probeThinkingOffRequested'),
                        OPENAI.index('for (k, v) in chatExtraBody'))
        # Chat turns keep their own setting: the agent path owns injectThinkingParams.
        self.assertIn('injectThinkingParams', (SRC / 'Providers/OpenAI/OpenAIAgentProvider.swift').read_text())

    def test_05_empty_reply_is_not_success(self):
        self.assertIn('throw QuickTestError.emptyReply', QUICK)
        self.assertIn('case emptyReply', QUICK)
        # The old "empty string still counts as success" branch must be gone.
        self.assertNotIn('} else if case .text = state {', QUICK)
        self.assertEqual(QUICK.count('recordSuccessfulTextQuickTest('), 2)

    def test_06_speedtest_empty_status(self):
        self.assertIn('static let emptyReplyStatus = "empty reply"', OPTIMIZER)
        self.assertIn('? Self.emptyReplyStatus', OPTIMIZER)
        self.assertIn('ChatOptimizer.emptyReplyStatus', PICKER)

    def test_07b_plain_empty_stream_also_falls_back(self):
        # "Ended with no text" is NOT an exception, so the catch-only fallback
        # never ran for the very models this fix targets.
        seg = OPTIMIZER.split('private func performLatencyProbe', 1)[1].split('} catch {', 1)[0]
        self.assertIn('retrying via agent path', seg)
        self.assertIn('probeViaAgentPath', seg)

    def test_07c_debug_rpc_agrees_with_ui(self):
        seg = QUICK.split('static func performTestStatic', 1)[1].split('} catch {', 1)[0]
        self.assertIn('throw QuickTestError.emptyReply', seg)

    def test_07d_responses_path_also_injects(self):
        seg = OPENAI.split('if probeThinkingOffRequested, !isCodexOAuth, body["reasoning"] == nil {', 1)
        self.assertEqual(len(seg), 2, 'Responses-path injection missing')
        self.assertIn('body["reasoning"] = ["effort": off]', seg[1])
        # No dead constant left behind.
        self.assertNotIn('probeThinkingOffHeader', OPENAI)

    def test_07_reasoning_counts_as_liveness(self):
        # A model that always reasons has no off tier; its thinking output is
        # still proof the request reached it.
        seg = OPTIMIZER.split('private func probeViaAgentPath', 1)[1].split('return LatencyProbe(seconds: nil, error: "no text returned")', 1)[0]
        self.assertIn('case .thinkingDelta(let t) = event', seg)
        self.assertIn('first-reasoning', seg)

    def test_08_runtime_if_available(self):
        swift = shutil.which('swiftc')
        if not swift:
            if ARGS.require_swift:
                self.fail('swiftc required: runtime tests may not skip in CI')
            self.skipTest('swiftc not installed; no Swift compile/runtime claim')
        code = (
            'import Foundation\n'
            'struct M { var reasoningEffortValues: [String]? }\n'
            'enum Probe {\n'
            '  static func off(_ m: M) -> String? {\n'
            '    let declared = m.reasoningEffortValues ?? []\n'
            '    if declared.contains("none") { return "none" }\n'
            '    if declared.contains("minimal") { return "minimal" }\n'
            '    return declared.isEmpty ? "none" : nil\n'
            '  }\n'
            '}\n'
            'precondition(Probe.off(M(reasoningEffortValues: ["none","high"])) == "none")\n'
            'precondition(Probe.off(M(reasoningEffortValues: ["minimal"])) == "minimal")\n'
            'precondition(Probe.off(M(reasoningEffortValues: ["low","high","max"])) == nil)\n'
            'precondition(Probe.off(M(reasoningEffortValues: [])) == "none")\n'
            'precondition(Probe.off(M(reasoningEffortValues: nil)) == "none")\n'
            'print("Swift probe-off-effort checks passed")\n'
        )
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'probe.swift'
            path.write_text(code)
            binary = Path(d) / 'probe'
            subprocess.run([swift, '-swift-version', '5', str(path), '-o', str(binary)],
                           check=True, timeout=180)
            subprocess.run([str(binary)], check=True, timeout=60)


if __name__ == '__main__':
    print('Probe empty-reply checks', flush=True)
    unittest.main(argv=[__file__, *UNITTEST_ARGS], verbosity=2)
