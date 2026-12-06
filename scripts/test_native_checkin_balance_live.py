#!/usr/bin/env python3
"""Offline check-in balance live regression using byte-exact production Swift.

No production source edits, credentials or HTTP. STATIC contracts/mutants are
not Swift execution. The main harness executes extracted WB/TRAE engines and
native QuotaStore/model/rules against explicit IO fakes. Companion generated
harnesses execute real VM/Coordinator/voice state, not UIKit/SwiftUI rendering,
Combine delivery or app Store lifecycle. --require-swift fails closed.
"""
import argparse
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import test_native_composer_credits as native
from test_prompt_rewrite_regression import code_mask, declaration

# These scoped lexical checks are pure functions of immutable source strings.
# Reuse unchanged fragments across semantic mutants instead of rescanning all
# models/rules for every control. Mutated content has a distinct cache key;
# caching neither skips a control nor treats extraction failure as detection.
code_mask = lru_cache(maxsize=256)(code_mask)
declaration = lru_cache(maxsize=256)(declaration)
native.balanced_swift_delimiters = lru_cache(maxsize=256)(native.balanced_swift_delimiters)

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "scripts/fixtures/NativeCheckinBalanceLiveRegression.swift"
COMPANIONS = (
    ("test_native_composer_credits.py", "NativeComposerCreditsRegression.swift"),
    ("test_composer_quota_refresh.py", "ComposerQuotaRefreshRegression.swift"),
    ("test_composer_balance_state.py", "ComposerBalanceStateRegression.swift"),
    ("test_voice_usage_hint.py", "VoiceUsageHintRegression.swift"),
)
WIRE = {
    "WIRE_ENDPOINT": "enum Endpoint:",
    "WIRE_STATUS_VALUE": "struct Status:",
    "WIRE_INTEGER": "private static func integer(",
    "WIRE_OBJECT": "private static func object(",
    "WIRE_STATUS": "static func status(",
    "WIRE_CLAIM": "static func acceptedClaim(",
}


def extract(s):
    p = native.extract(s)
    # Replace the old ACCOUNT-only namespace with the WHOLE shipping engine.
    p.pop("TRAE_ACCOUNT")
    p["TRAE_CHECKIN_ENGINE"] = declaration(s["trae_checkin_engine"], "final class TraeCheckInEngine")
    p.update({key: declaration(s["trae_wire"], needle) for key, needle in WIRE.items()})
    return p


def build(p, fixture):
    support_template = native.FIXTURE.read_text().split("struct RegressionFailure:", 1)[0]
    old = "enum TraeCheckInEngine { /*@@TRAE_ACCOUNT@@*/ }"
    if support_template.count(old) != 1:
        raise ValueError("expected old account-only namespace exactly once")
    support_template = support_template.replace(old, "@MainActor\n/*@@TRAE_CHECKIN_ENGINE@@*/")
    wire_marker = "    /*@@WIRE_CLASSIFY@@*/"
    if support_template.count(wire_marker) != 1:
        raise ValueError("wire classifier slot not unique")
    support_template = support_template.replace(wire_marker, wire_marker + "\n" +
        "\n".join("    /*@@" + key + "@@*/" for key in WIRE))
    support = native.build(p, support_template)
    # Reuse only account/config setup test helpers, not another state machine.
    old_fixture = native.FIXTURE.read_text()
    helpers = "\n".join(declaration(old_fixture, "static func " + name + "(")
                         for name in ("setup", "ticket"))
    # declaration() preserves the original line, including @MainActor. Do not
    # prepend another actor attribute to these byte-exact fixture helpers.
    for marker, value in [("NATIVE_SUPPORT", support), ("HELPERS", helpers)]:
        token = "/*@@" + marker + "@@*/"
        if fixture.count(token) != 1:
            raise ValueError("fixture slot not unique: " + marker)
        fixture = fixture.replace(token, value)
    if "/*@@" in fixture:
        raise ValueError("unresolved fixture injection slot")
    return fixture


def contracts(p, s):
    wb = code_mask(declaration(p["WB_ENGINE"], "private func perform("))
    wb_run = code_mask(declaration(p["WB_ENGINE"], "func run("))
    wait = code_mask(declaration(p["WB_ENGINE"], "private func wait("))
    valid = code_mask(declaration(p["WB_ENGINE"], "private func valid("))
    credit = code_mask(declaration(p["TRAE_ENGINE"], "func refresh("))
    validate = code_mask(declaration(p["TRAE_ENGINE"], "private func validate("))
    chain = code_mask(declaration(p["TRAE_CHECKIN_ENGINE"], "func run("))
    trae_run = code_mask(declaration(s["trae"], "func run(_ id:"))
    wb_callback = code_mask(declaration(s["wb"], "private(set) lazy var engine:"))
    trae_callback = code_mask(declaration(s["trae"], "func start()"))
    current = (code_mask(declaration(s["wb"], "private func currentAccount("))
               if "private func currentAccount(" in s["wb"] else "")
    controls = s["controls"]
    return {
        "complete declarations are balanced; full TRAE state machine, not account stub":
            all(native.balanced_swift_delimiters(value) for value in p.values())
            and all(token in p["TRAE_CHECKIN_ENGINE"] for token in
                    ["func run(", "func reset(", "private func validate(", "Wire.acceptedClaim("]),
        "WB accepted refresh clears record balance and credits before first await":
            native.before(wb, "records[id]?.balance = nil", "await")
            and native.before(wb, "records[id]?.credits = nil", "await")
            and native.before(wb, "balanceRefreshStarted?(acc)", "await"),
        "WB automatic checked-day reads summary without permitting another claim":
            "!checkedToday(id)" not in wb_run
            and "records[id]?.automatic == true" in wb_run
            and "acc.region == .china" in wb_run and "retryAfter" in wb_run
            and native.before(wb, "let mayClaim = intent != .status && (intent != .automatic || !checkedToday(id))", "await")
            and "if mayClaim && !checkedToday(id)" in wb,
        "WB configuration epoch is captured by Store and compared through whole Account":
            "var configurationVersion: UUID? = nil" in p["WB_ENGINE"]
            and native.ordered(current, "accounts.account(id)",
                "account.configurationVersion = NativeBalanceConfigurationGate.generation(id)", "return account")
            and "self?.currentAccount($0)" in wb_callback
            and "flight.account != acc" in wb_run and "account(acc.id) == acc" in valid
            and "account(id) == acc" in wb_run
            and "Keychain" not in current and "await" not in current,
        "WB summary parsed and accepted only after post-await and post-parse fence":
            native.ordered(wb, "let summary = try await transport(",
                "guard valid(acc, intent, generation)", "let credits = WorkBuddyCreditSummary.parse(data)",
                "guard valid(acc, intent, generation)", "balanceObserved?(acc, credits.remainingCredits)"),
        "WB coalescing uses real waiter ownership; only final cancellation revokes flight":
            "flights[id]?.waiters.insert(waiter)" in wb_run
            and "flights[id]?.waiters.remove(waiter)" in wait
            and "flights[id]?.waiters.isEmpty == true" in wait
            and "generation == flight.generation" in wait
            and "account(acc.id) == acc" in valid and "!Task.isCancelled" in valid,
        "WB Store accepted start invalidates once; resumed waiter cannot erase success":
            "engine.balanceRefreshStarted =" in wb_callback
            and "invalidateNativeBalance(instanceId: account.id)" in wb_callback
            and "pending.0 == account" in wb_callback
            and "observeNativeBalance(pending.1, remaining: remaining)" in wb_callback
            and "invalidateNativeBalance(" not in code_mask(declaration(s["wb"], "func run(_ id:")),
        "TRAE actual check-in chain status claim confirmation carries no entitlement guesses":
            native.ordered(chain, "let firstStatus = try Wire.status(",
                "Wire.acceptedClaim(", "let confirmation = try Wire.status(",
                "guard confirmation.checkedIn")
            and "balanceObserved" not in chain,
        "TRAE Store accepted preparation clears pending quota and credit record BEFORE check-in awaits":
            native.ordered(trae_run, "guard preparations[id] == nil, !engine.busy(id), !creditEngine.busy(id)",
                "let snapshot = await Self.load(id)", "Gate.shared.isCurrent(snapshot.stamp)",
                "guard let account else", "pendingBalanceObservations[id] = nil",
                "invalidateNativeBalance(instanceId: id)", "creditEngine.reset(id)",
                "if intent == .automatic { await engine.enterForeground(id) }")
            and native.ordered(trae_run.partition("await engine.run(id, intent: intent)")[2],
                "guard !Task.isCancelled", "currentAccount(id) == account",
                "invalidateNativeBalance(instanceId: id)", "await creditEngine.refresh(id)"),
        "TRAE Store refresh follows checked chain with lease and account revalidation":
            native.ordered(trae_run, "await engine.run(id, intent: intent)",
                "currentAccount(id) == account", "await creditEngine.refresh(id)")
            and native.before(trae_run, "invalidateNativeBalance(instanceId: id)", "await creditEngine.refresh(id)")
            and "pending.0 == account" in trae_callback
            and "switch summary.traeRemainingBalance" in trae_callback
            and "validBefore: summary.balanceValidBefore" in trae_callback,
        "TRAE accepted credit callback validates after transport and after parse":
            native.ordered(credit, "let reply = try await self.transport(acc)",
                "try self.validate(acc, flightID)", "let summary = try TraeCreditSummary.parse(",
                "try self.validate(acc, flightID)", "self.balanceObserved?(acc, summary)")
            and "records[id] = nil" in credit
            and "Task.checkCancellation()" in validate
            and "flights[acc.id]?.id == flightID, account(acc.id) == acc" in validate,
        "both real text and voice composer receive current hint value":
            len(re.findall(r"contextUsageHint:\s*vm\.contextUsageHint\b", code_mask(controls))) == 2,
    }


# Each control mutates a real production fragment in memory, never a fixture
# scenario or source file. It must break its OWN baseline-passing contract.
MUTANTS = (
    ("WB_ENGINE", "records[id]?.balance = nil", "", "WB accepted refresh"),
    ("WB_ENGINE", "records[id]?.credits = nil", "", "WB accepted refresh"),
    ("WB_ENGINE", "guard acc.region == .china, records[id]?.automatic == true,",
     "guard acc.region == .china, records[id]?.automatic == true, !checkedToday(id),", "WB automatic checked-day"),
    ("WB_ENGINE", "let mayClaim = intent != .status && (intent != .automatic || !checkedToday(id))",
     "let mayClaim = intent != .status", "WB automatic checked-day"),
    ("WB_ENGINE", "balanceObserved?(acc, credits.remainingCredits)", "balanceObserved?(acc, records[id]?.credit)", "WB summary"),
    ("WB_ENGINE", "flights[id]?.waiters.isEmpty == true", "true", "WB coalescing"),
    ("WB_ENGINE", "account(acc.id) == acc", "true", "WB coalescing"),
    ("TRAE_CHECKIN_ENGINE", "guard confirmation.checkedIn", "guard true", "TRAE actual"),
    ("TRAE_ENGINE", "try self.validate(acc, flightID)\n                self.records[id]", "self.records[id]", "TRAE accepted credit"),
)

SOURCE_MUTANTS = (
    ("wb", "account.configurationVersion = NativeBalanceConfigurationGate.generation(id)",
     "account.configurationVersion = nil", "WB configuration epoch"),
    ("trae", "pendingBalanceObservations[id] = nil\n        QuotaStore.shared.invalidateNativeBalance(instanceId: id)\n        creditEngine.reset(id)\n        if intent == .automatic",
     "if intent == .automatic", "TRAE Store accepted preparation"),
)
# Compile-safe semantic regressions. A compile error NEVER counts as detection.
RUNTIME_MUTANTS = (
    ("WB_ENGINE", "records[id]?.balance = nil\n            records[id]?.credits = nil", "",
     "WB failure clears record and composer then manual retry"),
    ("WB_ENGINE", "guard acc.region == .china, records[id]?.automatic == true,",
     "guard acc.region == .china, records[id]?.automatic == true, !checkedToday(id),",
     "WB checked automatic still reads authoritative summary"),
    ("WB_ENGINE", "let mayClaim = intent != .status && (intent != .automatic || !checkedToday(id))",
     "let mayClaim = intent != .status", "WB checked automatic false status must never claim"),
)


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def manifest(s, paths, p, program, out):
    wiring = {"WB_STORE_ACCOUNT": declaration(s["wb"], "private func currentAccount("),
              "WB_STORE_CALLBACKS": declaration(s["wb"], "private(set) lazy var engine:"),
              "TRAE_STORE_RUN": declaration(s["trae"], "func run(_ id:"),
              "TRAE_STORE_CALLBACKS": declaration(s["trae"], "func start()")}
    fragments = []
    for kind, parts in (("runtime", p), ("static-only", wiring)):
        for key, text in parts.items():
            matches = [name for name, source in s.items() if text in source]
            if len(matches) != 1:
                raise ValueError(f"{key}: expected one byte-exact source, got {matches}")
            name = matches[0]; source = s[name]; start = source.index(text)
            fragments.append(dict(name=key, kind=kind, path=paths[name], sha256=digest(text),
                start_byte=len(source[:start].encode()), length_bytes=len(text.encode()),
                start_line=source[:start].count("\n") + 1,
                end_line=source[:start + len(text)].count("\n") + 1,
                injected_count=program.count(text) if kind == "runtime" else 0))
    data = dict(schema=1, note="Extraction/structure evidence only; NOT a Swift typecheck or runtime pass",
        sources=[dict(path=paths[k], sha256=digest(v), bytes=len(v.encode())) for k, v in s.items()],
        fragments=fragments, harness=dict(path="NativeCheckinBalanceLiveRegression.swift", sha256=digest(program)),
        fixture=dict(path=str(FIXTURE.relative_to(ROOT)), sha256=digest(FIXTURE.read_text())),
        companions=[dict(script=a, harness=b) for a, b in COMPANIONS])
    path = out / "source-extraction-manifest.json"
    path.write_text(json.dumps(data, indent=2) + "\n")
    print("EMIT " + str(path), flush=True)


def runtime_output_accepted(returncode, stdout, stderr, expected_failure=None):
    """Read both streams; success text never overrides an unsuccessful exit."""
    output = stdout + "\n" + stderr
    if expected_failure:
        return returncode == 1 and "FAIL runtime: " + expected_failure + ":" in output
    return returncode == 0 and re.search(
        r"^SUMMARY runtime: (?:\d+ PASS, 0 FAIL|\d+ cases, \d+ assertions, 0 failures)$",
        output, re.MULTILINE) is not None


def compile_run(swiftc, swift, binary, expected_failure=None):
    try:
        compiled = subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library",
            str(swift), "-o", str(binary)], capture_output=True, text=True, timeout=120)
        (swift.parent / (swift.stem + ".compile.log")).write_text(compiled.stdout + compiled.stderr)
        if compiled.returncode:
            print(compiled.stdout + compiled.stderr, flush=True)
            return False  # In particular, NOT a killed runtime mutant.
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=90)
        (swift.parent / (swift.stem + ".runtime.log")).write_text(run.stdout + run.stderr)
        print(run.stdout + run.stderr, end="", flush=True)
        return runtime_output_accepted(run.returncode, run.stdout, run.stderr, expected_failure)
    except (OSError, subprocess.TimeoutExpired) as error:
        print("FAIL runtime tool invocation: " + str(error), flush=True)
        return False


def execute(args, out):
    out.mkdir(parents=True, exist_ok=True)
    passed = failed = 0

    def check(ok, label):
        nonlocal passed, failed
        passed += bool(ok); failed += not ok
        print(("PASS " if ok else "FAIL ") + label, flush=True)

    try:
        paths = dict(native.PATHS, controls="src/ios/Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
        s = {k: (ROOT / v).read_text() for k, v in paths.items()}
        p = extract(s); fixture = FIXTURE.read_text()
        checks = contracts(p, s)
        for label, ok in checks.items():
            check(ok, "STATIC " + label)
        for source_mutant, mutants in ((False, MUTANTS), (True, SOURCE_MUTANTS)):
            for key, old, new, prefix in mutants:
                changed = dict(s if source_mutant else p)
                changed[key] = changed[key].replace(old, new, 1)
                label = next(label for label in checks if label.startswith(prefix))
                # Extraction exceptions fail the runner; they are NOT detection.
                result = contracts(p, changed) if source_mutant else contracts(changed, s)
                check(checks[label] and old in (s if source_mutant else p)[key] and not result[label],
                      "STATIC negative semantic control: " + key + " / " + prefix)
        for key, old, new, scenario in RUNTIME_MUTANTS:
            check(p[key].count(old) == 1 and scenario in fixture,
                  "STATIC runtime mutant preparation only (NOT execution): " + scenario)
        program = build(p, fixture)
        check(all(program.count(value) == 1 for value in p.values()),
              f"STATIC all {len(p)} production fragments injected byte-exactly once")
        check(native.balanced_swift_delimiters(program), "STATIC whole harness balanced (NOT typecheck)")
        check(all(declaration(program, "static func " + name + "(").count("@MainActor") == 1
                  for name in ("setup", "ticket")),
              "STATIC reused helpers preserve exactly one MainActor attribute")
        success = "SUMMARY runtime: 17 PASS, 0 FAIL\n"
        check(runtime_output_accepted(0, success, "") and runtime_output_accepted(0, "", success)
              and runtime_output_accepted(0, "SUMMARY runtime: 19 cases, 88 assertions, 0 failures\n", ""),
              "STATIC runner accepts explicit zero-failure summaries on stdout or stderr (NOT Swift execution)")
        check(not runtime_output_accepted(1, success, "")
              and not runtime_output_accepted(0, "SUMMARY runtime: 16 PASS, 1 FAIL\n", "")
              and not runtime_output_accepted(0, "all done", "")
              and runtime_output_accepted(1, "", "FAIL runtime: target: assertion", "target")
              and not runtime_output_accepted(0, "FAIL runtime: target: assertion", "", "target")
              and not runtime_output_accepted(1, "FAIL runtime: wrong: assertion", "", "target"),
              "STATIC runner rejects unsuccessful missing-summary or wrong-mutant outputs (NOT Swift execution)")
        check(not any(t in code_mask(program) for t in ["URLSession", "SecItem", "ProviderKeychainHelper", "import UIKit", "import SwiftUI"]),
              "STATIC Foundation-only harness has no network Keychain or UI implementation")
        names = re.findall(r'await run\("[^\n]*", (\w+)\)', fixture)
        check(len(names) >= 15 and len(set(names)) == len(names)
              and all("static func " + name + "() async" in code_mask(fixture) for name in names),
              f"STATIC {len(names)} distinct scenario bodies registered (NOT runtime passes)")
        swift = out / "NativeCheckinBalanceLiveRegression.swift"
        swift.write_text(program)
        if args.emit_swift:
            args.emit_swift.parent.mkdir(parents=True, exist_ok=True)
            args.emit_swift.write_text(program)
        print("EMIT " + str(args.emit_swift or swift), flush=True)
        manifest(s, paths, p, program, out)
    except (ValueError, OSError, KeyError, StopIteration) as error:
        check(False, "STATIC extraction/fixture contract: " + str(error))
    # Companions own their byte-exact extractors, structural controls and real
    # VM/Coordinator/voice executions; do not copy their transition logic here.
    for script, filename in COMPANIONS:
        cmd = [sys.executable, str(ROOT / "scripts" / script), "--static-only", "--emit-swift", str(out / filename)]
        try:
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
            log = result.stdout + result.stderr
            (out / (Path(script).stem + ".static.log")).write_text(log)
            summaries = [line for line in log.splitlines() if line.startswith(("SUMMARY", "FAIL", "SKIP"))]
            print("\n".join(summaries[-8:]), flush=True)
            check(result.returncode == 0, "STATIC companion " + script)
        except (OSError, subprocess.TimeoutExpired) as error:
            check(False, "STATIC companion " + script + ": " + str(error))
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
    ok = True
    for filename in ["NativeCheckinBalanceLiveRegression.swift", *(b for _, b in COMPANIONS)]:
        path = out / filename
        accepted = compile_run(swiftc, path, out / path.stem)
        print(("PASS" if accepted else "FAIL") + " runtime harness: " + filename, flush=True)
        ok = accepted and ok
    if not ok:
        return 1
    for index, (key, old, new, scenario) in enumerate(RUNTIME_MUTANTS):
        changed = dict(p); changed[key] = p[key].replace(old, new, 1)
        path = out / f"LiveSemanticMutant{index + 1}.swift"
        path.write_text(build(changed, fixture))
        accepted = compile_run(swiftc, path, out / path.stem, expected_failure=scenario)
        print(("PASS" if accepted else "FAIL") + " runtime negative semantic control: " + scenario, flush=True)
        ok = accepted and ok
    return 0 if ok else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--static-only", action="store_true")
    mode.add_argument("--require-swift", action="store_true")
    parser.add_argument("--output-dir", type=Path, help="retain emitted harnesses, manifest and execution logs")
    parser.add_argument("--emit-swift", type=Path, metavar="PATH", help="also write the exact main Swift harness here")
    args = parser.parse_args()
    # A strict request cannot produce runtime evidence without a compiler.
    # Fail immediately; the separate --static-only run owns source evidence.
    if args.require_swift and shutil.which("swiftc") is None:
        print("FAIL runtime: swiftc unavailable; Swift compile and execution NOT run; static suite NOT run in this invocation", flush=True)
        return 1
    with tempfile.TemporaryDirectory(prefix="native-checkin-balance-live-") as tmp:
        out = args.output_dir or (args.emit_swift.parent / (args.emit_swift.stem + "-artifacts")
                                  if args.emit_swift else Path(tmp))
        return execute(args, out)


if __name__ == "__main__":
    raise SystemExit(main())
