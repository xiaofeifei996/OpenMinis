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
from test_quicktest_agent_fallback import swift_block, swift_function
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
        body = swift_function(OPENAI, 'func probeOffEffort()')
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
        self.assertEqual(OPTIMIZER.count('makeProbeProvider('), 0)
        bridge = swift_function(OPTIMIZER, 'private func performLatencyProbe(')
        self.assertIn('TestSession.measureTextLatency(entry: entry, startedAt: start)', bridge)

    def test_04_body_injection_is_guarded(self):
        seg = swift_block(OPENAI, 'if probeThinkingOffRequested, body["reasoning_effort"] == nil')
        self.assertIn('body["reasoning_effort"] = off', seg)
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
        seg = swift_function(QUICK, 'private static func performTest(')
        start, end = seg.index('case .text:'), seg.index('case .imageGen:')
        text_case = seg[start:end]
        self.assertIn('if plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty', text_case)
        self.assertEqual(text_case.count('performAgentTextProbe(entry: entry)'), 2)

    def test_07c_debug_rpc_agrees_with_ui(self):
        seg = swift_function(QUICK, 'static func performTestStatic(')
        self.assertIn('measureTextLatency(entry: entry)', seg)
        self.assertIn('throw QuickTestError.emptyReply', seg)

    def test_07d_responses_path_also_injects(self):
        seg = swift_block(OPENAI, 'if probeThinkingOffRequested, !isCodexOAuth, body["reasoning"] == nil')
        self.assertIn('body["reasoning"] = ["effort": off]', seg)
        # No dead constant left behind.
        self.assertNotIn('probeThinkingOffHeader', OPENAI)

    def test_07_reasoning_counts_as_liveness(self):
        # A model that always reasons has no off tier; its thinking output is
        # still proof the request reached it.
        seg = swift_function(QUICK, 'private static func performAgentTextProbe(')
        self.assertIn('case .thinkingDelta(let delta) = event', seg)
        self.assertIn('if accumulated.isEmpty && sawReasoning', seg)
        self.assertIn('(the model only produced reasoning output)', seg)
        self.assertLess(seg.index('for try await event in stream'),
                        seg.index('if accumulated.isEmpty && sawReasoning'))

    def test_08_runtime_if_available(self):
        swift = shutil.which('swiftc')
        if not swift:
            if ARGS.require_swift:
                self.fail('swiftc required: runtime tests may not skip in CI')
            self.skipTest('swiftc not installed; no Swift compile/runtime claim')
        code = (
            'import Foundation\n'
            'struct M { var reasoningEffortValues: [String]? }\n'
            'struct Probe {\n'
            '  let model: M\n'
            + swift_function(OPENAI, 'func probeOffEffort()') + '\n'
            '}\n'
            'precondition(Probe(model: M(reasoningEffortValues: ["none","high"])).probeOffEffort() == "none")\n'
            'precondition(Probe(model: M(reasoningEffortValues: ["minimal"])).probeOffEffort() == "minimal")\n'
            'precondition(Probe(model: M(reasoningEffortValues: ["low","high","max"])).probeOffEffort() == nil)\n'
            'precondition(Probe(model: M(reasoningEffortValues: ["high","max"])).probeOffEffort() == nil)\n'
            'precondition(Probe(model: M(reasoningEffortValues: ["none","low","high","max"])).probeOffEffort() == "none")\n'
            'precondition(Probe(model: M(reasoningEffortValues: [])).probeOffEffort() == "none")\n'
            'precondition(Probe(model: M(reasoningEffortValues: nil)).probeOffEffort() == "none")\n'
            'print("Swift production probeOffEffort checks passed")\n'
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
