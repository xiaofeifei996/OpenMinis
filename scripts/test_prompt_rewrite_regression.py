#!/usr/bin/env python3
"""Prompt-rewrite regression: extract production Swift, never call a real model.

Like test_speedtest_regression.py, compile unmodified production methods against
small fakes. --static-only does not claim Swift execution; --require-swift fails
if swiftc is missing. SwiftUI layout, real VM observation and provider transports
are intentionally outside this isolated fixture (device/app tests still apply).
"""
import argparse
from functools import lru_cache
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OPTIMIZER = ROOT / "src/ios/Agent/Chat/ChatOptimizer.swift"
COMPOSER = ROOT / "src/ios/Views/Chat/AIChatView/AIChatView+ComposerControls.swift"
FIXTURE = ROOT / "scripts/fixtures/PromptRewriteRegression.swift"
WORKFLOW = ROOT / ".github/workflows/workbuddy-oauth-check.yml"
UNCHANGED = "The model did not change the prompt. Try another model."
STRING_START = re.compile(r'(#{0,8})("""|")')


@lru_cache(maxsize=64)
def code_mask(text):
    """Keep offsets/braces, masking Swift comments and quoted/raw strings.

    This is a scoped declaration extractor, not a Swift parser. It understands
    nested block comments and multiline strings; interpolation is treated as
    part of its string. The compiler remains the authority in strict CI.
    """
    result = list(text)
    i = 0
    while i < len(text):
        start = i
        if text.startswith("//", i):
            end = text.find("\n", i)
            i = len(text) if end < 0 else end
        elif text.startswith("/*", i):
            depth = 1
            i += 2
            while i < len(text) and depth:
                if text.startswith("/*", i):
                    depth += 1
                    i += 2
                elif text.startswith("*/", i):
                    depth -= 1
                    i += 2
                else:
                    i += 1
            if depth:
                raise ValueError("unterminated Swift block comment")
        else:
            match = STRING_START.match(text, i)
            if not match:
                i += 1
                continue
            hashes, quotes = match.groups()
            closing = quotes + hashes
            escape = "\\" + hashes
            i += len(match.group())
            while i < len(text):
                if text.startswith(escape, i):
                    i += len(escape) + 1
                elif text.startswith(closing, i):
                    i += len(closing)
                    break
                else:
                    i += 1
            else:
                raise ValueError("unterminated Swift string")
        for j in range(start, i):
            if result[j] != "\n":
                result[j] = " "
    return "".join(result)


def declaration(text, needle):
    """Return one complete declaration byte-for-byte, not a hand-copied body."""
    mask = code_mask(text)
    matches = list(re.finditer(re.escape(needle), mask))
    if len(matches) != 1:
        raise ValueError(f"expected one declaration {needle!r}, got {len(matches)}")
    start = text.rfind("\n", 0, matches[0].start()) + 1
    opening = mask.index("{", matches[0].end())
    depth = 1
    for i in range(opening + 1, len(mask)):
        depth += (mask[i] == "{") - (mask[i] == "}")
        if depth == 0:
            return text[start:i + 1]
    raise ValueError(f"unclosed declaration {needle!r}")


def field(text, name):
    matches = re.findall(r"^    private (?:var|let) " + re.escape(name) + r": [^\n]+", text, re.M)
    if len(matches) != 1:
        raise ValueError(f"expected one production field {name!r}")
    return matches[0]


def section(text, begin, end):
    start = text.index(begin)
    stop = text.index(end, start)
    return text[start:stop]


def extract(optimizer, composer):
    return {
        "CONTEXT_MODELS": section(optimizer, "// BEGIN PromptRewriteContextModels", "// END PromptRewriteContextModels")
                        + "// END PromptRewriteContextModels",
        "MESSAGE_CONTEXT": declaration(composer, "private func promptRewriteContextSnapshot("),
        "ERRORS": declaration(optimizer, "enum ChatOptimizerError:"),
        "CACHE": field(optimizer, "rewriteCache"),
        "IN_FLIGHT": field(optimizer, "rewriteInFlight"),
        "TIMEOUT": field(optimizer, "rewriteCandidateTimeoutNanoseconds"),
        "COLLECT": declaration(optimizer, "private func collectRewriteCandidate("),
        "CANDIDATE_STREAM": declaration(optimizer, "private func rewriteCandidateStream("),
        "STREAMING": declaration(optimizer, "func optimizeStreaming("),
        "CANDIDATE": declaration(optimizer, "private func optimizeStreamForCandidate("),
        "OPTIMIZE": declaration(optimizer, "func optimize("),
        "INVALIDATE": declaration(optimizer, "func invalidateRewriteCache("),
        "RUN_UI": declaration(composer, "private func runOptimizePrompt()"),
    }


def contracts(parts, composer):
    ui = code_mask(parts["RUN_UI"])
    stream = code_mask(parts["STREAMING"])
    optimize = code_mask(parts["OPTIMIZE"])
    candidate = code_mask(parts["CANDIDATE_STREAM"])
    collect = code_mask(parts["COLLECT"])
    button = declaration(composer, "private var optimizePromptButton:")
    first_await = ui.find("await ")
    return {
        "native ProgressView and busy/blank disabled button":
            "ProgressView()" in code_mask(button)
            and ".disabled(optimizingPrompt || vm.inputText.trimmingCharacters" in button,
        "reentrant tap locked before first suspension":
            "guard !optimizingPrompt else { return }" in ui
            and 0 <= ui.find("optimizingPrompt = true") < first_await
            and "defer { optimizingPrompt = false }" in ui,
        "missing active model shows existing localized toast":
            'AppLocalized("No model selected")' in parts["RUN_UI"]
            and "MinisToast.show(" in ui[:first_await],
        "original input/session/draft/model captured before await":
            all(0 <= ui.find(token) < first_await for token in [
                "let original = vm.inputText", "let originalSessionId = vm.sessionId",
                "let originalDraftId = vm.draftId", "let originalContext = promptRewriteContextSnapshot(from: vm.messages)",
                "let originalScope = PromptRewriteScope(sessionId: originalSessionId, draftId: originalDraftId)",
                "guard let entry = vm.resolveCurrentEntry()"]),
        "UI awaits complete optimize with context, never consumes deltas":
            "try await ChatOptimizer.shared.optimize(original, using: entry," in ui
            and "context: originalContext, scope: originalScope" in ui
            and "optimizeStreaming(" not in ui and "for try await" not in ui,
        "UI applies exactly once and only if original text is unchanged":
            len(re.findall(r"vm\.inputText\s*=(?!=)", ui)) == 1
            and "if vm.inputText == original" in ui,
        "UI guards session/draft/entry before applying result":
            all(token in ui[first_await:ui.find("vm.inputText =")] for token in [
                "vm.sessionId == originalSessionId", "vm.draftId == originalDraftId",
                "vm.resolveCurrentEntry()?.id == entry.id",
                "promptRewriteContextSnapshot(from: vm.messages) == originalContext"]),
        "cancellation and failures cannot assign composer text":
            "Task.checkCancellation()" in ui and "error is CancellationError" in ui
            and "!Task.isCancelled" in ui
            and not re.search(r"vm\.inputText\s*=(?!=)", ui[ui.index("catch {"):]),
        "candidate output is buffered and emits one canonical winner":
            "collectRewriteCandidate(trimmed, using: cand, context: context)" in stream
            and "rewriteCandidateStream(text, using: entry, context: context)" in collect
            and "deltas.joined().trimmingCharacters(in: .whitespacesAndNewlines)" in candidate
            and "continuation.yield(out)" in stream
            and "for d in deltas" not in stream
            and stream.index("if out.isEmpty") < stream.index("continuation.yield(out)"),
        "production deadline is twenty seconds including opener and full stream":
            "= 20_000_000_000" in parts["TIMEOUT"]
            and "let timeout = rewriteCandidateTimeoutNanoseconds" in candidate
            and "try await optimizeStreamForCandidate(text, using: entry, context: context)" in candidate
            and "for try await chunk in stream" in candidate
            and "let deadline = Task" in candidate
            and "Task.sleep(nanoseconds: timeout)" in candidate
            and "URLError(.timedOut)" in candidate
            and "withTaskGroup" not in candidate and "withThrowingTaskGroup" not in candidate,
        "candidate termination cancels both producer and deadline":
            "continuation.onTermination" in candidate
            and "producer.cancel()" in candidate and "deadline.cancel()" in candidate,
        "canceled main producer terminates without candidate fallback/cache":
            "continuation.onTermination" in stream and "producer.cancel()" in stream
            and "if error is CancellationError || Task.isCancelled" in stream
            and "continuation.finish(throwing: CancellationError())" in stream
            and stream.count("Task.checkCancellation()") >= 2
            and optimize.count("Task.checkCancellation()") >= 2,
        "dedup waits for full candidate budget without swallowing cancellation":
            "Int(rewriteCandidateTimeoutNanoseconds / 100_000_000) * 3" in stream
            and "try? await Task.sleep" not in stream and "URLError(.timedOut)" in stream,
        "echo rejected even on last candidate with typed localized error":
            "if out == trimmed {" in stream
            and "lastError = ChatOptimizerError.unchangedRewrite" in stream
            and "isLast" not in stream
            and "case unchangedRewrite" in parts["ERRORS"]
            and f'AppLocalized("{UNCHANGED}"' in parts["ERRORS"],
        "candidate fallback still unique and bounded to three":
            "candidates.contains(where:" in stream and "candidates.count >= 3" in stream
            and "lastError = error" in stream,
        "empty final accumulator throws instead of echoing original":
            "guard !out.isEmpty else { throw ChatOptimizerError.emptyRewrite }" in optimize
            and "out.isEmpty ? trimmed" not in optimize,
        "cache and in-flight paths remain production implementations":
            "rewriteCache[key]" in stream and "rewriteInFlight.contains(key)" in stream
            and "defer { rewriteInFlight.remove(key) }" in stream,
        "cache key separates draft, selected model, scope and role-bearing context":
            all(token in parts["CONTEXT_MODELS"] for token in [
                "struct PromptRewriteCacheKey: Hashable", "let text: String", "let entryId: String",
                "let scope: PromptRewriteScope", "let context: PromptRewriteContext"])
            and "entryId: entry.id, scope: scope, context: context" in stream,
        "context mode never falls back to another provider":
            "if context.isEmpty {" in stream and "for e in availableEntries()" in stream,
        "production message adapter excludes internal and non-prose rows":
            all(token in parts["MESSAGE_CONTEXT"] for token in [
                "!message.isQueued", "!message.isCompactedHistory", "!message.isInternalBridge",
                "message.isUserTurnAnchor", "AgentCallback.isCallbackText(body)",
                "[Course correction from the delegating agent]",
                "The delegating agent has sent you a course correction. Read it and continue.",
                "[This run was interrupted and has been resumed."])
            and "case .compactDivider, .systemInfo" in parts["MESSAGE_CONTEXT"],
        "assistant blocks are authoritative and only text blocks are included":
            "if message.blocks.isEmpty" in parts["MESSAGE_CONTEXT"]
            and "message.blocks.filter { $0.kind == .text }" in parts["MESSAGE_CONTEXT"]
            and "Never fall back to content" in parts["MESSAGE_CONTEXT"],
        "context cleaner strips reminder/attachment markup and pasted markers":
            "stripSystemReminders(raw)" in parts["CONTEXT_MODELS"]
            and r'#"\[Pasted#[0-9]+\]"#' in parts["CONTEXT_MODELS"]
            and "<user-attached-files>" in parts["CONTEXT_MODELS"]
            and "[attached" in parts["CONTEXT_MODELS"],
        "context limits use newest-first Unicode character budgets":
            all(token in parts["CONTEXT_MODELS"] for token in [
                "maximumTurns = 8", "maximumCharactersPerTurn = 1_600",
                "maximumTotalCharacters = 6_000", "source.reversed()", "cleaned.prefix(count)"]),
        "context request encodes history and final draft as separate JSON data":
            all(token in parts["CONTEXT_MODELS"] for token in [
                "REFERENCE_HISTORY_JSON:", "CURRENT_DRAFT_JSON:", "encoder.encode(context.turns)",
                "encoder.encode(draft)", "guard !context.isEmpty else { return draft }"])
            and "PromptRewriteRequestBuilder.userContent(draft: trimmed, context: context)" in parts["CANDIDATE"],
        "success and stale-error UI paths compare current context snapshot":
            ui.count("promptRewriteContextSnapshot(from: vm.messages) == originalContext") >= 2,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--static-only", action="store_true")
    mode.add_argument("--require-swift", action="store_true")
    args = parser.parse_args()
    passed = failed = 0

    def check(condition, label):
        nonlocal passed, failed
        passed += bool(condition)
        failed += not condition
        print(("PASS static: " if condition else "FAIL static: ") + label, flush=True)

    try:
        optimizer = OPTIMIZER.read_text()
        composer = COMPOSER.read_text()
        parts = extract(optimizer, composer)
        fixture = FIXTURE.read_text()
        workflow = WORKFLOW.read_text()
        check(all(value in optimizer + composer for value in parts.values()),
              f"all {len(parts)} declarations/fields extracted byte-for-byte from current production")
        for label, condition in contracts(parts, composer).items():
            check(condition, label)
        for key in parts:
            check(fixture.count("/*@@" + key + "@@*/") == (2 if key == "OPTIMIZE" else 1),
                  "fixture has exact production injection slot: " + key)
        checks = contracts(parts, composer)
        # Negative controls prove checks reject historical/wiring regressions;
        # they mutate in-memory snippets ONLY, never any production file.
        mutants = [
            ("old UI streaming call", "RUN_UI", ".optimize(original, using: entry,",
             ".optimizeStreaming(original, using: entry,", "UI awaits complete optimize with context, never consumes deltas"),
            ("removed reentry guard", "RUN_UI", "guard !optimizingPrompt else { return }", "",
             "reentrant tap locked before first suspension"),
            ("missing session guard", "RUN_UI", "vm.sessionId == originalSessionId", "true",
             "UI guards session/draft/entry before applying result"),
            ("delta replay instead of canonical winner", "STREAMING", "continuation.yield(out)",
             "for d in deltas { continuation.yield(d) }", "candidate output is buffered and emits one canonical winner"),
            ("accept final echo", "STREAMING", "if out == trimmed {", "if out == trimmed && !isLast {",
             "echo rejected even on last candidate with typed localized error"),
            ("silently return original on empty stream", "OPTIMIZE",
             "guard !out.isEmpty else { throw ChatOptimizerError.emptyRewrite }", "return out.isEmpty ? trimmed : out",
             "empty final accumulator throws instead of echoing original"),
            ("removed candidate termination", "CANDIDATE_STREAM", "deadline.cancel()", "",
             "candidate termination cancels both producer and deadline"),
            ("removed cancellation short-circuit", "STREAMING",
             "if error is CancellationError || Task.isCancelled", "if false",
             "canceled main producer terminates without candidate fallback/cache"),
            ("double-escaped pasted marker regex", "CONTEXT_MODELS",
             r'#"\[Pasted#[0-9]+\]"#', r'#"\\[Pasted#[0-9]+\\]"#',
             "context cleaner strips reminder/attachment markup and pasted markers"),
            ("callback can leak into snapshot", "MESSAGE_CONTEXT",
             "!AgentCallback.isCallbackText(body)", "true",
             "production message adapter excludes internal and non-prose rows"),
            ("assistant tool payload can leak", "MESSAGE_CONTEXT",
             "if message.blocks.isEmpty", "if false",
             "assistant blocks are authoritative and only text blocks are included"),
            ("context can use fallback models", "STREAMING", "if context.isEmpty {", "if true {",
             "context mode never falls back to another provider"),
            ("changed context can overwrite composer", "RUN_UI",
             "promptRewriteContextSnapshot(from: vm.messages) == originalContext", "true",
             "success and stale-error UI paths compare current context snapshot"),
        ]
        for name, key, old, new, label in mutants:
            mutated = dict(parts)
            mutated[key] = parts[key].replace(old, new)
            check(checks[label] and old in parts[key] and not contracts(mutated, composer)[label],
                  "negative control rejects " + name)
        push = workflow.split("  push:", 1)[1].split("  pull_request:", 1)[0]
        pull = workflow.split("  pull_request:", 1)[1].split("  workflow_dispatch:", 1)[0]
        check(all("      - " + branch + "\n" in push and branch not in pull for branch in [
                  "fix/prompt-rewrite-20261206", "feature/contextual-prompt-rewrite-20261206"]),
              "CI rewrite branch allowlist additions are push-only")
        ci = workflow.index("python3 scripts/test_prompt_rewrite_regression.py --require-swift")
        check(workflow.index("python3 scripts/test_chat_optimizer.py") < ci
              < workflow.index("python3 scripts/test_speedtest_menu.py")
              and "set -euo pipefail" in workflow[workflow.rfind("      - name:", 0, ci):ci],
              "strict Swift CI runs immediately after existing optimizer tests")
        program = fixture
        for key, value in parts.items():
            if key == "TIMEOUT":
                # Explicit test-only constant override, NEVER a method rewrite.
                # Production remains 20s; individual fixture cases choose 10ms.
                value = value.replace("20_000_000_000", "FixtureTiming.candidateTimeoutNanoseconds")
            program = program.replace("/*@@" + key + "@@*/", value)
        check("= 20_000_000_000" in parts["TIMEOUT"]
              and "= FixtureTiming.candidateTimeoutNanoseconds" in program,
              "only timeout field initializer overridden for deterministic deadline tests")
        check("/*@@" not in program, "generated harness has no unresolved injection slots")
        check("URLSession" not in program and "import SwiftUI" not in program
              and "enum LLMProviderFactory" in fixture,
              "isolated harness uses scripted fake provider only; no network/UI frameworks")
    except (ValueError, OSError, KeyError) as error:
        check(False, "source extraction/fixture/CI wiring: " + str(error))
        program = ""

    print(f"SUMMARY static: {passed} PASS, {failed} FAIL", flush=True)
    if failed:
        print("SKIP runtime: static/source contract failed; Swift tests NOT run", flush=True)
        return 1
    if args.static_only:
        print("SKIP runtime: --static-only selected; Swift compile and execution NOT run", flush=True)
        return 0
    swiftc = shutil.which("swiftc")
    if not swiftc:
        if args.require_swift:
            print("FAIL runtime: --require-swift requires swiftc; Swift tests NOT run", flush=True)
            return 1
        print("SKIP runtime: swiftc unavailable; Swift compile and execution NOT run", flush=True)
        return 0
    with tempfile.TemporaryDirectory(prefix="prompt-rewrite-regression-") as tmp:
        swift = Path(tmp) / "PromptRewriteRegression.swift"
        binary = Path(tmp) / "prompt-rewrite-regression"
        swift.write_text(program)
        try:
            subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", str(swift), "-o", str(binary)],
                           check=True, timeout=120)
            subprocess.run([str(binary)], check=True, timeout=120)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            print(f"FAIL runtime: Swift compilation/execution: {error}", flush=True)
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
