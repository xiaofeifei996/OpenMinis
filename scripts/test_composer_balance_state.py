#!/usr/bin/env python3
"""Composer balance UI state: run extracted production Swift against tiny fakes.

No UIKit/layout, network, Keychain, or app observation. State methods and models
are injected byte-for-byte using test_prompt_rewrite_regression's extractors.
The actual 0.4s DispatchWorkItem debounce is retained; only text fitting and the
UIKit/Timer/RunLoop boundary are faked. Timer intervals are recorded (5s), and
fixture tests explicitly fire callbacks rather than waiting for wall-clock 5s.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from test_prompt_rewrite_regression import code_mask, declaration

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "src/ios/Views/Chat/ChatInputBar.swift"
MODELS = ROOT / "src/ios/Agent/Chat/ChatModels.swift"
FIXTURE = ROOT / "scripts/fixtures/ComposerBalanceStateRegression.swift"
METHODS = {
    "SYNC": "func syncContextUsageHint(",
    "SHOW": "private func showTransientHint(",
    "START": "private func startHintCarouselIfNeeded(",
    "STOP": "private func stopHintCarousel(",
    "TURN": "private func turnHintPage(",
    "CONSUME": "func consumeTransientHintIfNeeded(",
    "ROTATE": "func rotatePlaceholderOnFocus(",
    "REFRESH": "func refreshPlaceholderText(",
    "PAGE": "static func page(of ",
    "POOL": "private var placeholderPool:",
    "USAGE_POOL": "private var usagePoolPages:",
    "POOL_COUNT": "private var rotationPoolCount:",
    "USAGE_PAGE": "private func usagePage(",
    "APPLY_POOL": "private func applyPoolEntry(",
    "IS_ROTATED": "var isShowingRotatedHint:",
    "FIT_HINT": "private func fittedHint(",
}
FIELDS = (
    "placeholderPoolIndex hasFocusedOnce poolUsageFitWidth poolUsageFitBase "
    "contextHintGeneration contextHintDebounce lastSyncLogState transientHint "
    "hasUnconsumedTransientHint hasProtectedFirstFocus transientHintApplied "
    "transientHintFitWidth transientHintFitBase isTransientHintOnLabel "
    "transientPageIndex hintPageTimer hintPageInterval hintCarouselRounds "
    "hintPageTurns hintCompletedRounds hintCarouselFinished"
).split()


def extract(source, models):
    coordinator = declaration(source, "class Coordinator: NSObject, UITextViewDelegate")
    parts = {key: declaration(coordinator, needle) for key, needle in METHODS.items()}
    for name in FIELDS:
        pattern = (r"^        (?:(?:private(?:\(set\))?|static) )*(?:var|let) "
                   + re.escape(name) + r"\b[^\n]*")
        matches = list(re.finditer(pattern, code_mask(coordinator), re.M))
        if len(matches) != 1:
            raise ValueError(f"expected one stored field {name}, got {len(matches)}")
        start = matches[0].start()
        end = coordinator.find("\n", start)
        parts["FIELD_" + name] = coordinator[start:end]
    parts["CONTEXT_USAGE"] = declaration(models, "struct ContextUsage:")
    parts["CONTEXT_HINT"] = declaration(models, "struct ContextUsageHint:")
    return parts


def contracts(p):
    c = {key: code_mask(value) for key, value in p.items()}
    same = c["SYNC"].split("if hint.generation == contextHintGeneration {", 1)[-1].split(
        "contextHintGeneration = hint.generation", 1)[0]
    nil = c["SYNC"].split("guard let hint = parent.contextUsageHint else {", 1)[-1].split(
        "if hint.generation == contextHintGeneration", 1)[0]
    return {
        "production interval 5 seconds / completed-round budget 3":
            bool(re.search(r"=\s*5(?:\.0)?\s*$", c["FIELD_hintPageInterval"]))
            and bool(re.search(r"=\s*3\s*$", c["FIELD_hintCarouselRounds"]))
            and "hintCompletedRounds >= Self.hintCarouselRounds" in c["TURN"]
            and "if transientPageIndex == 0 { hintCompletedRounds += 1 }" in c["TURN"]
            and "hintPageTurns += 1" in c["TURN"],
        "consume cancels and clears pending debounce immediately":
            "contextHintDebounce?.cancel()" in c["CONSUME"]
            and "contextHintDebounce = nil" in c["CONSUME"],
        "show revalidates ownership, handled generation and exact snapshot":
            all(token in c["SHOW"] for token in ["guard hasUnconsumedTransientHint,",
                "contextHintGeneration == hint.generation", "transientHint == hint", "textView.text.isEmpty"]),
        "pending work owns captured generation and reads current snapshot":
            all(token in c["SYNC"] for token in ["let generation = hint.generation",
                "self.hasUnconsumedTransientHint", "self.contextHintGeneration == generation",
                "let current = self.transientHint, current.generation == generation",
                "self.showTransientHint(current, in: textView)"])
            and "self.showTransientHint(hint," not in c["SYNC"],
        "same-generation refresh cannot revive consumed state or reset budgets":
            "guard hasUnconsumedTransientHint, transientHint != hint else { return }" in same
            and "transientHint = hint" in same
            and not any(token in same for token in ["hintPageTurns =", "hintCompletedRounds =",
                "hintCarouselFinished =", "hasProtectedFirstFocus =", "hasUnconsumedTransientHint = true"]),
        "late page restarts only unfinished carousel":
            "!hintCarouselFinished" in c["START"] and "hint.pages.count > 1" in c["START"]
            and "startHintCarouselIfNeeded(in: textView)" in same,
        "quota removal repairs index and label then stops timer":
            "transientPageIndex >= hint.pages.count" in same and "transientPageIndex = 0" in same
            and "label.attributedText = fittedHint(hint," in same
            and "if hint.pages.count <= 1 { stopHintCarousel() }" in same,
        "nil invalidates work, timer, label but preserves handled generation":
            all(token in nil for token in ["contextHintDebounce?.cancel()", "contextHintDebounce = nil",
                "stopHintCarousel()", "hasUnconsumedTransientHint = false", "label.accessibilityLabel = nil",
                "label.text = placeholderPool[0]"])
            and not re.search(r"contextHintGeneration\s*=(?!=)", nil),
        "three completed cycles settle context and stop forever":
            all(token in c["TURN"] for token in ["hintCarouselFinished = true", "transientPageIndex = 0",
                "stopHintCarousel()"])
            and "if transientHintApplied { startHintCarouselIfNeeded(in: textView) }" in c["REFRESH"],
        "first focus protected, second focus cancels and retires":
            all(token in c["ROTATE"] for token in ["guard hasProtectedFirstFocus else {",
                "hasProtectedFirstFocus = true", "contextHintDebounce?.cancel()",
                "hasUnconsumedTransientHint = false", "applyPoolEntry("]),
        "VoiceOver pins pages / Reduce Motion bypasses transition / full a11y line":
            "!UIAccessibility.isVoiceOverRunning" in c["START"]
            and "!UIAccessibility.isVoiceOverRunning" in c["TURN"]
            and "if UIAccessibility.isReduceMotionEnabled" in c["SHOW"]
            and "if UIAccessibility.isReduceMotionEnabled" in c["TURN"]
            and "label.accessibilityLabel = hint.text" in c["SHOW"]
            and "label.accessibilityLabel = hint.text" in same,
        "real debounce kept unchanged at 0.4s":
            "DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)" in c["SYNC"],
    }


# Each mutation must break its specific production contract, not just fail
# extraction. Mutations exist solely in memory; no source edits occur.
MUTANTS = [
    ("remove consume cancellation", "CONSUME", "contextHintDebounce?.cancel()", "", "consume cancels"),
    ("remove show ownership", "SHOW", "guard hasUnconsumedTransientHint,", "guard true,", "show revalidates"),
    ("remove exact show snapshot", "SHOW", "transientHint == hint,", "", "show revalidates"),
    ("capture stale pending snapshot", "SYNC", "self.showTransientHint(current,", "self.showTransientHint(hint,", "pending work"),
    ("remove pending generation ownership", "SYNC", "self.contextHintGeneration == generation,", "", "pending work"),
    ("revive consumed same generation", "SYNC", "guard hasUnconsumedTransientHint, transientHint != hint else { return }",
     "guard transientHint != hint else { return }", "same-generation"),
    ("remove round budget", "TURN", "hintCompletedRounds >= Self.hintCarouselRounds", "false", "production interval"),
    ("restart finished carousel", "START", "!hintCarouselFinished,", "", "late page"),
]


def build(parts, fixture):
    slots = {"MODELS": "\n\n".join(parts[k] for k in ("CONTEXT_USAGE", "CONTEXT_HINT")),
             "FIELDS": "\n".join(parts["FIELD_" + k] for k in FIELDS),
             "METHODS": "\n\n".join(parts[k] for k in METHODS)}
    for key, value in slots.items():
        marker = "/*@@" + key + "@@*/"
        if fixture.count(marker) != 1:
            raise ValueError("expected exactly one fixture injection slot " + key)
        fixture = fixture.replace(marker, value)
    if "/*@@" in fixture:
        raise ValueError("unresolved fixture injection slot")
    return fixture


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--static-only", action="store_true")
    mode.add_argument("--require-swift", action="store_true")
    parser.add_argument("--emit-swift", type=Path, metavar="PATH", help="write the exact generated Swift harness")
    args = parser.parse_args()
    passed = failed = 0

    def check(ok, label):
        nonlocal passed, failed
        passed += bool(ok)
        failed += not ok
        print(("PASS " if ok else "FAIL ") + label, flush=True)

    try:
        source, models, fixture = SOURCE.read_text(), MODELS.read_text(), FIXTURE.read_text()
        parts = extract(source, models)
        check(all(value in source + models for value in parts.values()),
              f"all {len(parts)} production declarations/fields extracted byte-for-byte")
        checks = contracts(parts)
        for label, ok in checks.items():
            check(ok, label)
        for name, key, old, new, prefix in MUTANTS:
            changed = dict(parts)
            changed[key] = parts[key].replace(old, new)
            label = next(label for label in checks if label.startswith(prefix))
            check(old in parts[key] and not contracts(changed)[label], "negative mutant rejected: " + name)
        program = build(parts, fixture)
        mask = code_mask(program)
        for name in FIELDS:
            check(len(re.findall(r"\b(?:var|let) " + name + r"\b", mask)) == 1,
                  "no duplicate injected field: " + name)
        check(all(program.count(value) == 1 for value in parts.values()),
              "each complete production fragment appears exactly once, with no timing/body rewrites")
        check("import UIKit" not in program and "import SwiftUI" not in program
              and "URLSession" not in program and "SecItem" not in program,
              "Foundation-only harness has no UIKit/SwiftUI/network/Keychain")
        check("var bounds = FixtureTextBounds()" in fixture
              and "struct FixtureTextBounds" in fixture
              and "var width: CGFloat { size.width }" in fixture
              and "r.view.bounds.size.width = 200" in fixture
              and "CGRect(" not in fixture,
              "geometry boundary is width-only; no platform CGRect initializer overlay")
        fixture_code = code_mask(fixture)
        registered = re.findall(r"await run\([^\n]*, (\w+)\)", fixture)
        check(len(registered) >= 19 and len(set(registered)) == len(registered)
              and all("static func " + name + "() async" in fixture_code for name in registered),
              "at least 19 distinct async scenario bodies are registered")
        check("@MainActor final class Coordinator" in fixture_code
              and "@MainActor static func main() async" in fixture_code
              and "func fixtureTick() { hintPageTimer?.fire() }" in fixture_code
              and "callback(self)" in fixture_code,
              "MainActor async entry and explicit Timer fire use production callback")
        if args.emit_swift:
            args.emit_swift.write_text(program)
            print("EMIT " + str(args.emit_swift), flush=True)
    except (ValueError, OSError, KeyError) as error:
        check(False, "extraction/fixture: " + str(error))
        program = ""
    print(f"SUMMARY static: {passed} PASS, {failed} FAIL", flush=True)
    if failed:
        print("SKIP runtime: static/source contract failed; Swift NOT run", flush=True)
        return 1
    if args.static_only:
        print("SKIP runtime: --static-only; Swift compile and execution NOT run", flush=True)
        return 0
    swiftc = shutil.which("swiftc")
    if not swiftc:
        print(("FAIL" if args.require_swift else "SKIP") +
              " runtime: swiftc unavailable; Swift compile and execution NOT run", flush=True)
        return 1 if args.require_swift else 0
    with tempfile.TemporaryDirectory(prefix="composer-balance-regression-") as tmp:
        swift, binary = Path(tmp) / "ComposerBalanceStateRegression.swift", Path(tmp) / "regression"
        swift.write_text(program)
        try:
            subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", str(swift), "-o", str(binary)],
                           check=True, timeout=120)
            subprocess.run([str(binary)], check=True, timeout=90)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            print(f"FAIL runtime: {error}", flush=True)
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
