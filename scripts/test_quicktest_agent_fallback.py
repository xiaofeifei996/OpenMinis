#!/usr/bin/env python3
"""Static contracts for the shared native completed-response text test.

These are source-wiring checks, NOT Swift compile/runtime tests. In particular,
plain failures (including HTTP 429) retain the native agent fallback semantics.
"""
from pathlib import Path
import argparse
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "src/ios/Views/Providers/ModelQuickTestSheet.swift"
OPTIMIZER = ROOT / "src/ios/Agent/Chat/ChatOptimizer.swift"


def swift_block(source: str, marker: str) -> str:
    """Extract one balanced Swift block, failing closed on a missing seam.

    Mask comments and string literals before counting braces. Never substitute
    an empty body or the remainder of the file when a marker/terminator moves.
    This intentionally handles the ordinary literals used by these test seams;
    it is a source contract extractor, not a general Swift parser.
    """
    if source.count(marker) != 1:
        raise ValueError(f"expected one Swift marker: {marker!r}")
    start = source.index(marker)
    literals = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\[\s\S]|[^"\\])*"')
    masked = literals.sub(lambda m: ''.join('\n' if c == '\n' else ' ' for c in m[0]), source)
    opening = masked.find('{', start + len(marker))
    if opening < 0:
        raise ValueError(f"missing opening brace: {marker!r}")
    depth = 0
    for index in range(opening, len(masked)):
        if masked[index] == '{':
            depth += 1
        elif masked[index] == '}':
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise ValueError(f"unterminated Swift block: {marker!r}")


def swift_function(source: str, signature: str) -> str:
    body = swift_block(source, signature)
    start = source.index(signature)
    line_start = source.rfind('\n', 0, start) + 1
    prefix = source[line_start:start]
    # A method must end at its own indentation, never at a subsequent type's
    # closing brace after a missing method terminator.
    indent = re.match(r'[ \t]*', prefix)[0]
    if not body.endswith('\n' + indent + '}'):
        raise ValueError(f"invalid Swift method boundary: {signature!r}")
    return body


def check_source() -> bool:
    text = SOURCE.read_text()
    optimizer = OPTIMIZER.read_text()
    try:
        plain = swift_function(text, 'private static func performTextProbe(')
        agent = swift_function(text, 'private static func performAgentTextProbe(')
        perform = swift_function(text, 'private static func performTest(')
        measure = swift_function(text, 'static func measureTextLatency(')
        run = swift_function(text, 'func runAll()')
        debug = swift_function(text, 'static func performTestStatic(')
        bridge = swift_function(optimizer, 'private func performLatencyProbe(')
        text_case = perform[perform.index('case .text:'):perform.index('case .imageGen:')]
        wb_loop = swift_block(plain, 'for try await chunk in stream')
        agent_loop = swift_block(agent, 'for try await event in stream')
    except (ValueError, IndexError) as error:
        print(f"FAIL: native text source extraction: {error}")
        return False

    checks = [
        ('speed test delegates to the shared native measurement',
         'TestSession.measureTextLatency(entry: entry, startedAt: start)' in bridge
         and 'seconds: measurement.elapsed' in bridge),
        ('speed-test bridge owns no duplicate provider or cache writes',
         all(token not in bridge for token in ('makeProbeProvider(', 'makeAgentProvider(',
              'streamMessage(', 'sendMessage(', 'streamAgentMessageClamped(', 'cache.',
              'recordSuccessfulTextQuickTest(', 'recordFailedTextQuickTest('))),
        ('UI and debug Quick Test use the same measurement',
         'Self.measureTextLatency(entry: entry, startedAt: start)' in run
         and 'measureTextLatency(entry: entry)' in debug),
        ('shared measurement awaits completed native text before timing',
         'try await performTest(.text, entry: entry)' in measure
         and 'throw QuickTestError.emptyReply' in measure
         and measure.index('try await performTest(') < measure.index('Date().timeIntervalSince(start)')),
        ('shared measurement has no publication/cache side effects',
         all(token not in measure for token in ('ChatOptimizer.shared', 'cache.',
              'NotificationCenter', 'recordSuccessfulTextQuickTest(', 'recordFailedTextQuickTest('))),
        ('plain request retains original prompt and full sendMessage response',
         "Hi! I'm setting you up in Minis. Say hello back in one short, friendly sentence." in plain
         and 'try await provider.sendMessage(' in plain and 'return resp.text' in plain
         and 'systemPrompt: nil, maxTokens: 128, temperature: nil' in plain),
        ('WorkBuddy variants retain their native streaming route',
         'quickTestType == .workBuddyChina || quickTestType == .workBuddyAI' in plain
         and 'try await provider.streamMessage(' in plain),
        ('WorkBuddy accumulates the full stream and returns only after EOF',
         'accumulated += delta' in wb_loop
         and not re.search(r'\b(return|break)\b', wb_loop)
         and plain.index(wb_loop) < plain.index('return accumulated')),
        ('empty plain reply retries through the agent path',
         'if plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty' in text_case
         and text_case.count('performAgentTextProbe(entry: entry)') == 2),
        ('plain failure retains fallback including 429; cancellation is rethrown',
         'retrying via agent path' in text_case and '} catch {' in text_case
         and 'if Task.isCancelled || error is CancellationError { throw CancellationError() }' in text_case
         and all(token not in text_case for token in ('429', 'isThrottle', 'isRateLimited'))),
        ('agent retry uses the real factory with a one-off session',
         'AIChatViewModel.makeAgentProvider(' in agent
         and 'OpenCodeChannel.oneOffSessionId()' in agent),
        ('agent retry retains its original native request shape',
         'AgentMessage(role: .user, parts: [.text("hi")])' in agent
         and 'provider.streamAgentMessageClamped(' in agent
         and 'systemPrompt: nil' in agent and 'tools: []' in agent
         and 'maxTokens: 128' in agent and 'thinkingLevel: .off' in agent),
        ('agent text and reasoning consume through EOF, not first-token return',
         'case .textDelta(let delta) = event' in agent_loop
         and 'accumulated += delta' in agent_loop
         and 'case .thinkingDelta(let delta) = event' in agent_loop
         and 'sawReasoning = true' in agent_loop
         and not re.search(r'\b(return|break)\b', agent_loop)
         and agent.index(agent_loop) < agent.index('if accumulated.isEmpty && sawReasoning')),
        ('reasoning-only completed response retains native success semantics',
         'return AppLocalized("(the model only produced reasoning output)")' in agent
         and agent.rstrip().endswith('return accumulated\n    }')),
        ('fallback does not use the lightweight completion envelope',
         'streamMessage(' not in agent and 'sendMessage(' not in agent),
    ]
    ok = True
    for name, found in checks:
        print(('PASS' if found else 'FAIL') + ': ' + name)
        ok &= found
    return ok


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--static-only", action="store_true")
    parser.parse_args()
    ok = check_source()
    print("SKIP: Swift runtime tests (static checks only)" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
