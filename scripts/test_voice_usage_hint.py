#!/usr/bin/env python3
"""Extract the real MainActor voice hint window; no SwiftUI, devices or services.

--static-only validates extraction/wiring, NOT compilation or runtime behavior.
--require-swift fails without swiftc. --emit-swift writes the complete harness.
The class (including @MainActor) is injected byte-for-byte. Minimal observation,
animation and hint-value fakes surround it; Task.sleep/cancellation are real.
Only fixture call arguments shorten debounce/duration; production stays 0.4/3.5s.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from test_prompt_rewrite_regression import code_mask, declaration

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "src/ios/Views/Chat/Voice/InlineVoiceInputView.swift"
FIXTURE = ROOT / "scripts/fixtures/VoiceUsageHintRegression.swift"
NEEDLE = "@MainActor\nfinal class VoiceUsageHintPresentation: ObservableObject"
MARKER = "/*@@PRESENTATION@@*/"


def contracts(source, presentation):
    ui = code_mask(declaration(source, "struct InlineVoiceInputView: View"))
    owner = code_mask(presentation)
    announce = code_mask(declaration(presentation, "func announce("))
    refresh = code_mask(declaration(presentation, "func refresh("))
    consume = code_mask(declaration(presentation, "func consume("))
    recording = code_mask(declaration(presentation, "func setRecording("))
    finish = code_mask(declaration(presentation, "private func finishWindow("))
    status = code_mask(declaration(source, "private var statusLineText:"))
    return {
        "complete StateObject type has explicit MainActor isolation":
            owner.startswith("@MainActor\nfinal class VoiceUsageHintPresentation: ObservableObject {")
            and owner.rstrip().endswith("}")
            and "@Published private(set) var visibleHint: ContextUsageHint?" in owner
            and "@StateObject private var voiceUsagePresentation = VoiceUsageHintPresentation()" in ui,
        "UI has no removed voiceUsageHint/voiceUsageHintGeneration reads or storage":
            not re.search(r"\b(?:voiceUsageHint|voiceUsageHintGeneration)\b", ui)
            and "voiceUsagePresentation.visibleHint" in status,
        "task identity is generation, not replaceable content":
            bool(re.search(r"\.task\(id: contextUsageHint\?\.generation\)\s*\{\s*"
                           r"\[voiceUsagePresentation, hint = contextUsageHint,\s*"
                           r"recording = viewModel\.state == \.recording\] in\s*"
                           r"voiceUsagePresentation\.setRecording\(recording\)\s*"
                           r"await voiceUsagePresentation\.announce\(hint,\s*"
                           r"debounce: Self\.usageHintDebounce, duration: Self\.usageHintDuration,\s*"
                           r"isRecording: recording\)", ui)),
        "onChange content and recording callbacks reach reference-owned window":
            bool(re.search(r"\.onChange\(of: contextUsageHint\)\s*\{\s*"
                           r"\[voiceUsagePresentation\] hint in\s*voiceUsagePresentation\.refresh\(hint\)", ui))
            and bool(re.search(r"\.onChange\(of: viewModel\.state\)\s*\{\s*"
                               r"\[voiceUsagePresentation\] newState in\s*"
                               r"voiceUsagePresentation\.setRecording\(newState == \.recording\)", ui)),
        "production debounce/duration remain 0.4 and 3.5 seconds":
            bool(re.search(r"static let usageHintDebounce: TimeInterval = 0\.4\b", ui))
            and bool(re.search(r"static let usageHintDuration: TimeInterval = 3\.5\b", ui)),
        "same-generation refresh changes snapshot, never creates token/timer":
            "guard let hint else { consume(); return }" in refresh
            and "latestHint = hint" in refresh and "visibleHint = hint" in refresh
            and "handledGeneration == hint.generation" in refresh
            and "activeWindow != nil" in refresh and "visibleHint != nil" in refresh
            and not re.search(r"\b(?:Task|UUID)\b|\b(?:handledGeneration|activeWindow)\s*=(?!=)", refresh),
        "consume invalidates pending/visible but preserves handled generation":
            all(s in consume for s in ["activeWindow = nil", "latestHint = nil", "visibleHint = nil"])
            and not re.search(r"handledGeneration\s*=(?!=)", consume),
        "recording consumes both pending and visible and refuses initial show":
            "recording = value" in recording and "if value { consume() }" in recording
            and "guard !recording, !isRecording else { return }" in announce,
        "announce stages latest same generation before clearing old window":
            "let current = latestHint?.generation == hint.generation ? latestHint : hint" in announce
            and announce.index("let current =") < announce.index("consume()\n")
            and "latestHint = current" in announce,
        "window uses real sleeps and token-owned cancellation/defer":
            "guard !Task.isCancelled else { return }" in announce
            and "guard handledGeneration != hint.generation else { return }" in announce
            and "let token = UUID()" in announce
            and "defer { finishWindow(token, generation: hint.generation) }" in announce
            and announce.count("activeWindow == token") >= 2
            and "guard activeWindow == token else { return }" in finish
            and "if latestHint?.generation == generation { latestHint = nil }" in finish
            and "activeWindow = nil" in finish and "visibleHint = nil" in finish
            and "withAnimation(.easeInOut(duration: 0.25)) { finishWindow(token, generation: hint.generation) }" in announce
            and "let current = latestHint, current.generation == hint.generation" in announce
            and "visibleHint = current" in announce
            and "Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))" in announce
            and "Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))" in announce
            and announce.count("catch { return }") == 2,
    }


MUTANTS = [
    ("removed status property", "source", "if let hint = voiceUsagePresentation.visibleHint", "if let hint = voiceUsageHint", "UI has no removed"),
    ("content-keyed task", "source", ".task(id: contextUsageHint?.generation)", ".task(id: contextUsageHint)", "task identity"),
    ("lost content callback", "source", "voiceUsagePresentation.refresh(hint)", "ignore(hint)", "onChange content"),
    ("changed production duration", "source", "usageHintDuration: TimeInterval = 3.5", "usageHintDuration: TimeInterval = 7.0", "production debounce"),
    ("stale captured snapshot", "owner", "visibleHint = current", "visibleHint = hint", "window uses"),
    ("unsafe old defer", "owner", "defer { finishWindow(token, generation: hint.generation) }", "defer { consume() }", "window uses"),
    ("cleanup drops staged generation", "owner", "if latestHint?.generation == generation { latestHint = nil }", "latestHint = nil", "window uses"),
    ("cleanup ignores window ownership", "owner", "guard activeWindow == token else { return }", "", "window uses"),
    ("replay consumed generation", "owner", "guard handledGeneration != hint.generation else { return }", "", "window uses"),
    ("allow recording at task start", "owner", "guard !recording, !isRecording else { return }", "", "recording consumes"),
]


def build(presentation, fixture):
    if fixture.count(MARKER) != 1:
        raise ValueError("expected exactly one complete class injection slot")
    result = fixture.replace(MARKER, presentation)
    if "/*@@" in result:
        raise ValueError("unresolved injection slot")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--static-only", action="store_true")
    mode.add_argument("--require-swift", action="store_true")
    parser.add_argument("--emit-swift", type=Path, metavar="PATH")
    args = parser.parse_args()
    passed = failed = 0

    def check(ok, label):
        nonlocal passed, failed
        passed += bool(ok)
        failed += not ok
        print(("PASS static: " if ok else "FAIL static: ") + label, flush=True)

    try:
        source, fixture = SOURCE.read_text(), FIXTURE.read_text()
        presentation = declaration(source, NEEDLE)
        check(presentation in source and presentation.startswith("@MainActor\n"),
              "entire annotated production class extracted byte-for-byte")
        checks = contracts(source, presentation)
        for label, ok in checks.items():
            check(ok, label)
        for name, target, old, new, prefix in MUTANTS:
            original = source if target == "source" else presentation
            changed = original.replace(old, new)
            label = next(k for k in checks if k.startswith(prefix))
            result = contracts(changed if target == "source" else source,
                               changed if target == "owner" else presentation)
            check(old in original and not result[label], "negative control rejects " + name)
        program = build(presentation, fixture)
        check(program.count(presentation) == 1,
              "class injected once with no timing/body/isolation substitutions")
        check(set(re.findall(r"^import (\w+)", program, re.M)) == {"Foundation"}
              and not re.search(r"\b(?:URLSession|SecItem|UIKit|SwiftUI)\b", code_mask(program)),
              "Foundation-only harness has no network/credentials/UI dependencies")
        names = re.findall(r'await run\("[^"\n]+", (\w+)\)', fixture)
        check(len(names) >= 12 and len(names) == len(set(names))
              and all("static func " + name + "() async throws" in code_mask(fixture) for name in names),
              "12+ distinct registered async runtime scenario bodies (NOT executed by static checks)")
        check("@MainActor\n@main" in fixture and "Task.sleep(nanoseconds:" in fixture
              and "Task { @MainActor in" in fixture,
              "fixture entry/tasks are MainActor; real sleeps are bounded by runner timeout")
        if args.emit_swift:
            args.emit_swift.write_text(program)
            print("EMIT " + str(args.emit_swift), flush=True)
    except (OSError, ValueError, KeyError) as error:
        check(False, "extraction/fixture: " + str(error))
        program = ""
    print(f"SUMMARY static: {passed} PASS, {failed} FAIL", flush=True)
    if failed:
        print("SKIP runtime: static contract failed; Swift compile/execution NOT run", flush=True)
        return 1
    if args.static_only:
        print("SKIP runtime: --static-only; Swift compile/execution NOT run", flush=True)
        return 0
    swiftc = shutil.which("swiftc")
    if not swiftc:
        print(("FAIL" if args.require_swift else "SKIP") +
              " runtime: swiftc unavailable; Swift compile/execution NOT run", flush=True)
        return 1 if args.require_swift else 0
    with tempfile.TemporaryDirectory(prefix="voice-usage-hint-") as tmp:
        swift, binary = Path(tmp) / "VoiceUsageHintRegression.swift", Path(tmp) / "regression"
        swift.write_text(program)
        try:
            subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", str(swift), "-o", str(binary)],
                           check=True, timeout=120)
            subprocess.run([str(binary)], check=True, timeout=20)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            print(f"FAIL runtime: {error}", flush=True)
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
