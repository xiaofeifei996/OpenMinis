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


SCENARIOS = (
    "latestDuringDebounce", "visibleRefreshDoesNotExtend", "consumedRefreshNeverRevives",
    "nilClearsPending", "nilClearsVisible", "canceledOldTaskCannotClearNew",
    "expiredOldTaskCannotClearNew", "recordingConsumesPending", "recordingConsumesVisible",
    "recordingAtStartRefusesShow", "restoreSameGenerationDoesNotReplay",
    "stagedChangeBeatsTaskCapture", "newGenerationIsIndependent", "nilAnnounceClearsWindow",
    "activeCancellationClearsWindow", "stagedNewGenerationSurvivesOldCleanup",
    "stagedNewGenerationSurvivesOldExpiry",
)


def fixture_contracts(fixture):
    code = code_mask(fixture)
    pending = code_mask(declaration(fixture, "fileprivate func regressionPending("))
    started = code_mask(declaration(fixture, "fileprivate func regressionStarted("))
    boundary = code_mask(declaration(fixture, "static func whilePending<Result>("))
    launch = code_mask(declaration(fixture, "static func launch("))
    join = code_mask(declaration(fixture, "static func joinChildren("))
    run = code_mask(declaration(fixture, "static func run("))
    timing = code_mask(declaration(fixture, "static func visibleRefreshDoesNotExtend("))
    cases = {name: code_mask(declaration(fixture, "static func " + name + "(")) for name in SCENARIOS}
    names = re.findall(r'await run\("[^"\n]+", (\w+)\)', fixture)
    return {
        "fixture retains all 17 registered async scenarios":
            tuple(names) == SCENARIOS
            and all("static func " + name + "() async throws" in code for name in names),
        "fixture pending probes read real token/generation/payload/visibility only":
            all(s in pending for s in ["activeWindow != nil", "handledGeneration == generation",
                                      "latestHint?.generation == generation", "visibleHint == nil"])
            and "handledGeneration == generation" in started
            and not re.search(r"(?<![=!<>])=(?!=)|\b(?:Task|consume|refresh|announce)\b", pending + started),
        "fixture pending operation shares observed MainActor turn":
            "_ operation: @MainActor () throws -> Result" in boundary
            and "while !owner.regressionStarted(generation)" in boundary
            and "ProcessInfo.processInfo.systemUptime < deadline" in boundary
            and "await Task.yield()" in boundary
            and bool(re.search(r"try require\(owner\.regressionPending\(generation\),\s*\)\s*"
                               r"return try operation\(\)", boundary))
            and "pause(" not in boundary,
        "fixture pending cases operate inside observed boundary, not short sleeps":
            all("try await whilePending(owner) {" in cases[name] and "pause(" not in cases[name]
                for name in ["latestDuringDebounce", "nilClearsPending", "recordingConsumesPending",
                             "canceledOldTaskCannotClearNew"])
            and "try require(owner.visibleHint == nil," in cases["latestDuringDebounce"]
            and bool(re.search(r"whilePending\(owner\)\s*\{\s*owner.refresh\(nil\)\s*\}", cases["nilClearsPending"]))
            and bool(re.search(r"whilePending\(owner\)\s*\{\s*owner.setRecording\(true\)\s*"
                               r"owner.setRecording\(false\)\s*\}", cases["recordingConsumesPending"]))
            and bool(re.search(r"whilePending\(owner\)\s*\{\s*try require\(owner.visibleHint == nil,\s*\)\s*"
                               r"owner.refresh\(hint\(1,\s*\)\)\s*\}", cases["latestDuringDebounce"]))
            and bool(re.search(r"whilePending\(owner\)\s*\{\s*launch\(owner, hint\(2,\s*\)\)\s*\}",
                               cases["canceledOldTaskCannotClearNew"])),
        "fixture every child is registered and cancel-joined before registry reset":
            code.count("Task { @MainActor in") == 1
            and not re.search(r"Task\.(?:detached|init)|with(?:Throwing)?TaskGroup|async let", code)
            and "let child = Task { @MainActor in" in launch
            and bool(re.search(r"children.append\(child\)\s*return child", launch))
            and bool(re.search(r"for child in children \{ child.cancel\(\) \}\s*"
                               r"for child in children \{ await child.value \}\s*children.removeAll\(\)", join)),
        "fixture success and failure both join before result or next recorder reset":
            bool(re.search(r"precondition\(children.isEmpty,\s*\)\s*HintWrites.shown = \[\]\s*"
                           r"HintWrites.transitions = \[\]", run))
            and bool(re.search(r"do \{ try await body\(\) \}\s*"
                               r"catch \{ failure = String\(describing: error\) \}\s*"
                               r"await joinChildren\(\)\s*if let failure", run))
            and run.index("await joinChildren()") < run.index("failed += 1")
            and run.index("await joinChildren()") < run.index("passed += 1")
            and code.count("HintWrites.shown = []") == 1
            and code.count("HintWrites.transitions = []") == 1,
        "fixture history still detects transient replay, nil and recording flashes":
            "if let hint { HintWrites.shown.append(hint) }" in code
            and all("try require(HintWrites.shown.isEmpty," in cases[name] for name in
                    ["nilClearsPending", "recordingConsumesPending", "recordingAtStartRefusesShow"])
            and all("try require(HintWrites.shown == [hint()]," in cases[name] for name in
                    ["consumedRefreshNeverRevives", "restoreSameGenerationDoesNotReplay"])
            and "try require(HintWrites.shown == [hint(1," in cases["latestDuringDebounce"],
        "fixture refresh timing uses actual monotonic publication/clear, unchanged bound":
            "HintWrites.transitions.append(HintTransition(hint: hint, at: ProcessInfo.processInfo.systemUptime))" in code
            and "duration: 0.40" in timing
            and "let refreshedIndex = HintWrites.transitions.count - 1" in timing
            and "HintWrites.transitions[refreshedIndex].hint == refreshed" in timing
            and "HintWrites.transitions.dropFirst(refreshedIndex + 1).first(where: { $0.hint == nil })" in timing
            and "let refreshedAt = HintWrites.transitions[refreshedIndex].at" in timing
            and "try require(cleared.at - refreshedAt < 0.30," in timing
            and "try require(HintWrites.shown == [hint(), refreshed]," in timing
            and "Date(" not in timing,
        "fixture refresh boundary uses original publication and delayed atomic live operation":
            "let publicationDeadline = ProcessInfo.processInfo.systemUptime + 0.6" in timing
            and bool(re.search(r"while owner.visibleHint == nil && ProcessInfo.processInfo.systemUptime < publicationDeadline\s*"
                               r"\{\s*await Task.yield\(\)\s*\}", timing))
            and "let original = HintWrites.transitions.first(where: { $0.hint == hint() })" in timing
            and "let originalDeadline = original.at + 0.40" in timing
            and "let refreshTarget = original.at + 0.24" in timing
            and "while ProcessInfo.processInfo.systemUptime < refreshTarget { await Task.yield() }" in timing
            and "try require(ProcessInfo.processInfo.systemUptime < originalDeadline," in timing
            and "try require(refreshedAt >= refreshTarget && refreshedAt < originalDeadline," in timing
            and bool(re.search(r"try require\(owner.visibleHint == hint\(\),\s*\)\s*"
                               r"owner.refresh\(refreshed\)\s*"
                               r"try require\(owner.visibleHint == refreshed,\s*\)", timing))
            and "pause(" not in timing and "await visible(" not in timing,
        "fixture expiry observed with bounded yielding before any task join or cancellation":
            "let expiryDeadline = refreshedAt + 0.30" in timing
            and bool(re.search(r"while owner.visibleHint != nil && ProcessInfo.processInfo.systemUptime < expiryDeadline\s*"
                               r"\{\s*await Task.yield\(\)\s*\}", timing))
            and timing.count("await task.value") == 1
            and 0 <= timing.find("try require(cleared.at - refreshedAt < 0.30,") < timing.find("await task.value")
            and not re.search(r"\.(?:cancel|consume|announce|setRecording)\(", timing)
            and timing.count("owner.refresh(") == 1,
        "fixture expiry postconditions reject early clear and drain uncancelled producer":
            "try require(cleared.at >= originalDeadline," in timing
            and bool(re.search(r"try require\(owner.visibleHint == nil,\s*\)\s*"
                               r"try require\(!task.isCancelled,\s*\)\s*await task.value\s*"
                               r"try require\(owner.visibleHint == nil,\s*\)\s*"
                               r"try require\(HintWrites.shown == \[hint\(\), refreshed\],\s*\)", timing)),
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
    ("refresh restarts window ownership", "owner", "visibleHint = hint",
     "activeWindow = UUID()\n        visibleHint = hint", "same-generation refresh"),
]


# These mutate only in-memory fixture copies. Each must hit one real site and
# fail its intended contract; they are static negative controls, not Swift runs.
FIXTURE_MUTANTS = [
    ("lost original debounce-bypass guard",
     'try require(owner.visibleHint == nil, "debounce was bypassed")',
     'try require(true, "debounce was bypassed")', "fixture pending cases"),
    ("missing pending token", "activeWindow != nil && handledGeneration == generation",
     "handledGeneration == generation", "fixture pending probes"),
    ("wrong pending generation", "activeWindow != nil && handledGeneration == generation",
     "activeWindow != nil && handledGeneration != nil", "fixture pending probes"),
    ("missing pending payload", "&& latestHint?.generation == generation && visibleHint == nil",
     "&& visibleHint == nil", "fixture pending probes"),
    ("pending accepts visible", "&& latestHint?.generation == generation && visibleHint == nil",
     "&& latestHint?.generation == generation", "fixture pending probes"),
    ("suspension between pending check and operation", "return try operation()",
     "await Task.yield(); return try operation()", "fixture pending operation"),
    ("short-sleep pending assumption", "try await whilePending(owner) { owner.refresh(nil) }",
     "try await pause(0.015); owner.refresh(nil)", "fixture pending cases"),
    ("recording moved outside pending turn",
     "try await whilePending(owner) {\n            owner.setRecording(true)\n            owner.setRecording(false)\n        }",
     "try await whilePending(owner) {}\n        owner.setRecording(true)\n        owner.setRecording(false)",
     "fixture pending cases"),
    ("unregistered child", "children.append(child)", "", "fixture every child"),
    ("children not canceled", "for child in children { child.cancel() }", "", "fixture every child"),
    ("children not awaited", "for child in children { await child.value }", "", "fixture every child"),
    ("failure skips cleanup", "catch { failure = String(describing: error) }",
     "catch { failure = String(describing: error); return }", "fixture success and failure"),
    ("runner skips cleanup", "await joinChildren()", "", "fixture success and failure"),
    ("missing scenario registration", 'await run("nil clears pending", nilClearsPending)',
     "", "fixture retains all 17"),
    ("discarded publication history", "if let hint { HintWrites.shown.append(hint) }",
     "", "fixture history"),
    ("continuation-time deadline", "cleared.at - refreshedAt < 0.30",
     "ProcessInfo.processInfo.systemUptime - refreshedAt < 0.30", "fixture refresh timing"),
    ("relaxed refresh deadline", "cleared.at - refreshedAt < 0.30",
     "cleared.at - refreshedAt < 0.50", "fixture refresh timing"),
    # The delay is still 0.24 real seconds; only its observation mechanism
    # changes from a relative sleep to an absolute publication-based yield.
    ("lost real refresh delay", "while ProcessInfo.processInfo.systemUptime < refreshTarget { await Task.yield() }",
     "", "fixture refresh boundary"),
    ("fabricated transition clock", "at: ProcessInfo.processInfo.systemUptime",
     "at: 0", "fixture refresh timing"),
    ("continuation-based original deadline", "let originalDeadline = original.at + 0.40",
     "let originalDeadline = ProcessInfo.processInfo.systemUptime + 0.40", "fixture refresh boundary"),
    ("shortened real refresh delay", "let refreshTarget = original.at + 0.24",
     "let refreshTarget = original.at + 0.12", "fixture refresh boundary"),
    ("unbounded publication observation", "owner.visibleHint == nil && ProcessInfo.processInfo.systemUptime < publicationDeadline",
     "owner.visibleHint == nil", "fixture refresh boundary"),
    ("suspension between live check and refresh", "        owner.refresh(refreshed)",
     "        await Task.yield(); owner.refresh(refreshed)", "fixture refresh boundary"),
    ("late refresh accepts missed original deadline", "refreshedAt >= refreshTarget && refreshedAt < originalDeadline",
     "refreshedAt >= refreshTarget", "fixture refresh boundary"),
    ("unbounded expiry observation", "owner.visibleHint != nil && ProcessInfo.processInfo.systemUptime < expiryDeadline",
     "owner.visibleHint != nil", "fixture expiry observed"),
    ("relaxed expiry polling bound", "let expiryDeadline = refreshedAt + 0.30",
     "let expiryDeadline = refreshedAt + 0.50", "fixture expiry observed"),
    ("task awaited before expiry evidence", "        let expiryDeadline = refreshedAt + 0.30",
     "        await task.value\n        let expiryDeadline = refreshedAt + 0.30", "fixture expiry observed"),
    ("cancel supplies expiry evidence", "        let expiryDeadline = refreshedAt + 0.30",
     "        task.cancel()\n        let expiryDeadline = refreshedAt + 0.30", "fixture expiry observed"),
    ("shortened duration accepted as expiry",
     '        try require(cleared.at >= originalDeadline, "original visible duration was shortened")',
     "", "fixture expiry postconditions"),
    ("cancelled producer accepted",
     '        try require(!task.isCancelled, "cancellation supplied expiry evidence")',
     "", "fixture expiry postconditions"),
    ("completion replay not checked",
     '        try require(owner.visibleHint == nil, "task completion revived expired content")',
     "", "fixture expiry postconditions"),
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
        fixture_checks = fixture_contracts(fixture)
        for label, ok in fixture_checks.items():
            check(ok, label)
        for name, old, new, prefix in FIXTURE_MUTANTS:
            label = next(k for k in fixture_checks if k.startswith(prefix))
            changed = fixture.replace(old, new)
            result = fixture_contracts(changed)
            check(fixture.count(old) == 1 and changed != fixture and not result[label],
                  "negative fixture control rejects " + name)
        program = build(presentation, fixture)
        check(program.count(presentation) == 1,
              "class injected once with no timing/body/isolation substitutions")
        check(set(re.findall(r"^import (\w+)", program, re.M)) == {"Foundation"}
              and not re.search(r"\b(?:URLSession|SecItem|UIKit|SwiftUI)\b", code_mask(program)),
              "Foundation-only harness has no network/credentials/UI dependencies")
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
