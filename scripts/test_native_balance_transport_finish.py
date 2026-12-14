#!/usr/bin/env python3
"""Controlled transport regression; no application, HTTP, keychain or UIKit.

Extracts the complete production responseLines(), raw and parsed stream builders
(including gated teardown), unchanged, plus the real TRAE dialect file.
The fixture uses real Swift AsyncThrowingStream but controlled URLSession-shaped
AsyncBytes: cancel is deliberately NOT an iterator termination acknowledgement.
This is NOT Darwin URLSession runtime coverage. --require-swift is for Mac CI;
--static-only never reports runtime PASS. Compile failures never kill mutants.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from test_prompt_rewrite_regression import code_mask, declaration

ROOT = Path(__file__).resolve().parents[1]
PROVIDER = ROOT / "src/ios/Providers/OpenAI/OpenAIProvider.swift"
DIALECT = ROOT / "src/ios/Providers/Trae/TraeStreamDialect.swift"
FIXTURE = ROOT / "scripts/fixtures/NativeBalanceTransportFinishRegression.swift"


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def extract(source, dialect):
    stream = declaration(source, "private func streamMessage(")
    raw = declaration(source, "private func streamRaw(")

    def consumer(method, marker):
        # Include the captured trace and data task, not just the closure.
        closure = declaration(method, marker)
        start = method.index("let streamTrace = trace.streamTrace")
        return method[start:method.index(closure) + len(closure)]

    return {
        "PUMP": declaration(source, "private static func responseLines("),
        "RAW": consumer(raw, "let lineStream = AsyncThrowingStream"),
        "PARSER": consumer(stream, "return AsyncThrowingStream"),
        "DIALECT": dialect,
    }


def build(parts, template):
    for name, text in parts.items():
        slot = "/*@@" + name + "@@*/"
        if template.count(slot) != 1:
            raise ValueError("missing/duplicate fixture slot: " + name)
        template = template.replace(slot, text)
    if "/*@@" in template:
        raise ValueError("unresolved fixture slot")
    return template


def gated_teardown(consumer):
    termination = declaration(consumer, "continuation.onTermination")
    gate = declaration(termination, "LLMCancelGate.shared.enqueue(")
    return (consumer.count("let dataTask = byteStream.task") == 1
        and consumer.index("let dataTask = byteStream.task") < consumer.index("Self.responseLines(")
        and "afterHandshakeOf: dataTask) {" in gate
        and consumer.count(".cancel()") == 1
        and re.search(r"dataTask\.cancel\(\)\s+session\.finishTasksAndInvalidate\(\)", gate) is not None)


def contracts(parts, source):
    pump = code_mask(parts["PUMP"])
    raw = code_mask(parts["RAW"])
    parser = code_mask(parts["PARSER"])
    finish = "await Self.finishNativeBalanceRequest(nativeConsumption)"
    final = code_mask(declaration(source, "private static func finishNativeBalanceRequest("))
    done = code_mask(declaration(parts["PARSER"], "if payload =="))
    return {
        "pump.no-business-marker-break": "break" not in pump,
        "pump.no-pre-iterator-cancellation-exit": "Task.checkCancellation" not in pump,
        "pump.sole-finish-after-iteration": pump.count(finish) == 1
            and pump.index("for try await line in bytes.lines") < pump.index(finish)
            and finish not in declaration(pump, "for try await line in bytes.lines"),
        "pump.termination-does-not-finish": "finishNativeBalanceRequest" not in raw
            and "onTermination" not in pump,
        "pump.cancel-real-task": gated_teardown(raw) and ".cancel()" not in pump,
        "pump.translation-error-drains": "translationError = error" in pump
            and "continuation.finish(throwing: error)" in declaration(pump, "for try await line in bytes.lines")
            and "guard translationError == nil else { continue }" in pump
            and "if let translationError { throw translationError }" in pump,
        "parser.cancel-real-task": gated_teardown(parser),
        "streams.forward-consumption": all(value.count("Self.responseLines(byteStream,") == 1
            and "nativeConsumption: consumption, continuation: " + sink + ")" in value
            for value, sink in ((raw, "continuation"), (parser, "sink"))),
        "parser.no-balance-finish": "finishNativeBalanceRequest" not in parser,
        "parser.done-immediate": "break" in done and "continue" not in done
            and "streamEnded" not in parser,
        "sink.no-restamp-or-cancellation-skip": "NativeBalanceRefreshCoordinator.shared.requestFinished(consumption)" in final
            and "credentialForRequest" not in final and "Task.isCancelled" not in final,
    }


# Each negative control must fail its named contract; no silent missing anchors.
CANCEL = "                    dataTask.cancel()\n"
TEARDOWN = CANCEL + "                    session.finishTasksAndInvalidate()\n"
EARLY_FINISH = CANCEL + "                    Task { await Self.finishNativeBalanceRequest(consumption) }\n"
CONTROLS = (
    ("restore-DONE-break", "PUMP", "// TraeStreamState ignores later frames itself.",
     "// TraeStreamState ignores later frames itself.\n                                if state.streamEnded { break }", "pump.no-business-marker-break"),
    ("restore-early-cancellation-check", "PUMP", "for try await line in bytes.lines {",
     "for try await line in bytes.lines {\n                        try Task.checkCancellation()", "pump.no-pre-iterator-cancellation-exit"),
    ("remove-real-pump-cancel", "RAW", CANCEL, "", "pump.cancel-real-task"),
    ("remove-real-parser-cancel", "PARSER", CANCEL, "", "parser.cancel-real-task"),
    ("finish-in-termination", "RAW", CANCEL, EARLY_FINISH, "pump.termination-does-not-finish"),
    ("finish-in-parser-termination", "PARSER", CANCEL, EARLY_FINISH, "parser.no-balance-finish"),
    ("duplicate-finish", "PUMP", "await Self.finishNativeBalanceRequest(nativeConsumption)",
     "await Self.finishNativeBalanceRequest(nativeConsumption)\n                await Self.finishNativeBalanceRequest(nativeConsumption)", "pump.sole-finish-after-iteration"),
    ("delay-parser-DONE", "PARSER", "                            break\n                        }\n\n                        for one in [payload]",
     "                            continue\n                        }\n\n                        for one in [payload]", "parser.done-immediate"),
    ("remove-translation-drain", "PUMP", "guard translationError == nil else { continue }", "", "pump.translation-error-drains"),
)
RUNTIME_MUTANTS = (
    ("DONE-break", "PUMP", "// TraeStreamState ignores later frames itself.",
     "// TraeStreamState ignores later frames itself.\n                                if state.streamEnded { break }", "TRAE raw DONE waits for EOF"),
    ("finish-on-cancel-request", "RAW", CANCEL, EARLY_FINISH, "TRAE raw cancellation waits for acknowledgement"),
    ("duplicate-finish", "PUMP", "await Self.finishNativeBalanceRequest(nativeConsumption)",
     "await Self.finishNativeBalanceRequest(nativeConsumption)\n                await Self.finishNativeBalanceRequest(nativeConsumption)", "TRAE raw DONE waits for EOF"),
    ("parser-cancel-not-propagated", "PARSER", TEARDOWN, "", "TRAE parsed cancellation waits for acknowledgement"),
    ("parser-direct-byte-cancel-removed", "PARSER", CANCEL, "", "TRAE cancellation before first next reaches byte task"),
    ("parser-DONE-delayed", "PARSER", "                            break\n                        }\n\n                        for one in [payload]",
     "                            continue\n                        }\n\n                        for one in [payload]", "normal parsed DONE succeeds before EOF"),
)


def mutate(parts, spec):
    name, key, old, new, _ = spec
    if parts[key].count(old) != 1:
        raise ValueError("mutation anchor is not unique: " + name)
    changed = dict(parts)
    changed[key] = changed[key].replace(old, new, 1)
    return changed


def manifest(sources, parts, template, program, output):
    fragments = []
    for key, text in parts.items():
        path = DIALECT if key == "DIALECT" else PROVIDER
        origin = sources[path]
        if origin.count(text) != 1 or program.count(text) != 1:
            raise ValueError("ambiguous extraction: " + key)
        start = origin.index(text)
        offset = len(origin[:start].encode())
        length = len(text.encode())
        if path.read_bytes()[offset:offset + length] != text.encode():
            raise ValueError("byte-exact provenance mismatch")
        fragments.append(dict(name=key, path=str(path.relative_to(ROOT)),
            start_byte=offset, length_bytes=length, start_line=origin[:start].count("\n") + 1,
            sha256=digest(text)))
    report = dict(schema=1,
        boundary="Unmodified production pump, raw and parsed stream builders, TRAE dialect; real AsyncThrowingStream; controlled AsyncBytes/session, ready gate, trace and balance sink. No actual URLSession/app/coordinator/UI/credential runtime.",
        sources=[dict(path=str(path.relative_to(ROOT)), sha256=digest(text)) for path, text in sources.items()],
        fragments=fragments, fixture_sha256=digest(template), harness_sha256=digest(program))
    (output / "source-extraction-manifest.json").write_text(json.dumps(report, indent=2) + "\n")


def accepted(result, names, failure=None):
    text = result.stdout + "\n" + result.stderr
    passed = re.findall(r"^PASS runtime: (.+)$", text, re.M)
    failed = re.findall(r"^FAIL runtime: (.*?):", text, re.M)
    if failure:
        return result.returncode == 1 and failed == [failure] and not passed and "SUMMARY runtime: 0 PASS, 1 FAIL" in text
    return (result.returncode == 0 and passed == names and not failed
        and f"SUMMARY runtime: {len(names)} PASS, 0 FAIL" in text)


def runtime(swiftc, parts, template, names, output):
    def compile_run(name, values, selected=None):
        source = output / (name + ".swift")
        binary = output / name
        source.write_text(build(values, template))
        result = subprocess.run([swiftc, "-parse-as-library", str(source), "-o", str(binary)],
            capture_output=True, text=True, timeout=180)
        (output / (name + ".compile.log")).write_text(result.stdout + result.stderr)
        if result.returncode:
            print("FAIL compile (NOT mutant kill): " + name)
            print(result.stderr)
            return None
        print("PASS compile: " + name)
        result = subprocess.run([str(binary)] + ([selected] if selected else []),
            capture_output=True, text=True, timeout=45)
        (output / (name + ".runtime.log")).write_text(result.stdout + result.stderr)
        return result
    baseline = compile_run("baseline", parts)
    if baseline is None or not accepted(baseline, names):
        if baseline is not None:
            print(baseline.stdout + baseline.stderr)
        return False
    print(baseline.stdout, end="")
    success = True
    for spec in RUNTIME_MUTANTS:
        result = compile_run("mutant-" + spec[0], mutate(parts, spec), spec[4])
        if result is not None and accepted(result, [], failure=spec[4]):
            print("PASS runtime mutant killed by named assertion: " + spec[0])
        else:
            print("FAIL runtime mutant: " + spec[0])
            if result is not None:
                print(result.stdout + result.stderr)
            success = False
    return success


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--static-only", action="store_true")
    mode.add_argument("--require-swift", action="store_true")
    parser.add_argument("--emit-dir", type=Path)
    args = parser.parse_args()
    sources = {path: path.read_text() for path in (PROVIDER, DIALECT)}
    template = FIXTURE.read_text()
    parts = extract(sources[PROVIDER], sources[DIALECT])
    program = build(parts, template)
    names = re.findall(r'await run\("([^"\n]+)"\)', template)
    if len(names) != 24 or len(set(names)) != 24:
        raise ValueError("expected 24 unique runtime registrations")
    for spec in RUNTIME_MUTANTS:
        if spec[4] not in names:
            raise ValueError("unregistered runtime mutant target")
        build(mutate(parts, spec), template)  # verify every anchor even without swiftc
    checks = contracts(parts, sources[PROVIDER])
    for name, good in checks.items():
        print(("PASS" if good else "FAIL") + " static: " + name)
    if not all(checks.values()):
        return 1
    for spec in CONTROLS:
        changed = mutate(parts, spec)
        if contracts(changed, sources[PROVIDER])[spec[4]]:
            raise ValueError("static negative control survived: " + spec[0])
        print("PASS static negative control: " + spec[0])
    # Rejection controls for the runner: missing case, false summary, compiler
    # failure and crash must never be confused with semantic mutant kills.
    bad_results = (
        subprocess.CompletedProcess([], 0, "SUMMARY runtime: 24 PASS, 0 FAIL\n", ""),
        subprocess.CompletedProcess([], 1, "", "compile error"),
        subprocess.CompletedProcess([], -6, "", "crash"),
        subprocess.CompletedProcess([], 0, "FAIL runtime: unrelated: no\nSUMMARY runtime: 0 PASS, 1 FAIL\n", ""),
    )
    for index, result in enumerate(bad_results):
        if accepted(result, names) or accepted(result, [], failure=names[0]):
            raise ValueError("runner accepted invalid output")
        print("PASS runner negative control: " + str(index + 1))
    with tempfile.TemporaryDirectory(prefix="native-balance-transport-") as temporary:
        output = args.emit_dir.resolve() if args.emit_dir else Path(temporary)
        output.mkdir(parents=True, exist_ok=True)
        (output / "extracted.swift").write_text(program)
        manifest(sources, parts, template, program, output)
        print(f"PASS extraction: {len(parts)} byte-exact fragments; {len(names)} registered runtime cases; {len(RUNTIME_MUTANTS)} registered runtime mutants")
        print(f"SUMMARY static: {len(checks)} contracts, {len(CONTROLS)} source negative controls, 4 runner negative controls")
        if args.static_only:
            print("SKIP runtime: --static-only; 0 Swift compilations, 0 runtime cases, 0 semantic mutant kills")
            return 0
        swiftc = shutil.which("swiftc")
        if swiftc is None:
            print("FAIL runtime: swiftc required but unavailable" if args.require_swift else "SKIP runtime: swiftc unavailable; 0 Swift compilations, 0 runtime cases, 0 semantic mutant kills")
            return 1 if args.require_swift else 0
        return 0 if runtime(swiftc, parts, template, names, output) else 1


if __name__ == "__main__":
    raise SystemExit(main())
