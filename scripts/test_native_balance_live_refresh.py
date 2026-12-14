#!/usr/bin/env python3
"""LOCAL ONLY: byte-exact production scheduler + parser extraction regression.

Never starts the application, reads credentials, performs HTTP, or changes sources.
STATIC wiring checks are NOT UI/QuotaStore/transport runtime coverage. Compile and
runtime mutants are separate stages: a compiler failure NEVER kills a mutant.
"""
import argparse
import contextlib
from dataclasses import dataclass
import hashlib
import io
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from unittest.mock import patch

from test_prompt_rewrite_regression import code_mask, declaration

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "scripts/fixtures/NativeBalanceLiveRefreshRegression.swift"
PATHS = {
    "coordinator": "src/ios/Providers/Quota/NativeBalanceRefreshCoordinator.swift",
    "store": "src/ios/Providers/Quota/QuotaStore.swift",
    "openai": "src/ios/Providers/OpenAI/OpenAIProvider.swift",
    "factory": "src/ios/Providers/LLMProviderFactory.swift",
    "wb_store": "src/ios/Providers/WorkBuddy/WorkBuddyCheckInStore.swift",
    "trae_store": "src/ios/Providers/Trae/TraeCheckInStore.swift",
    "wb_summary": "src/ios/Providers/WorkBuddy/WorkBuddyCreditSummary.swift",
    "trae_summary": "src/ios/Providers/Trae/TraeCreditSummary.swift",
    "trae_wire": "src/ios/Providers/Trae/TraeCheckInProtocol.swift",
    "project": "src/ios/Minis.xcodeproj/project.pbxproj",
    "wb_manager": "src/ios/Providers/WorkBuddy/WorkBuddyChinaOAuthManager.swift",
    "wb_gate": "src/ios/Providers/WorkBuddy/WorkBuddyOAuthCredentialGate.swift",
    "wb_flow": "src/ios/Providers/WorkBuddy/WorkBuddyChinaOAuthFlow.swift",
}


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def balanced(text):
    stack = []
    for char in code_mask(text):
        if char in "{([":
            stack.append(char)
        elif char in "})]":
            if not stack or stack.pop() != {"}": "{", ")": "(", "]": "["}[char]:
                return False
    return not stack


def ordered(text, *tokens):
    at = 0
    for token in tokens:
        index = text.find(token, at)
        if index < 0:
            return False
        at = index + len(token)
    return True


def method(source, needle):
    return code_mask(declaration(source, needle))


def build(parts, template):
    for name, value in parts.items():
        token = "/*@@" + name + "@@*/"
        if template.count(token) != 1:
            raise ValueError("fixture slot must occur once: " + token)
        template = template.replace(token, value)
    if "/*@@" in template:
        raise ValueError("unresolved extraction slot")
    return template


def write_manifest(sources, parts, program, output):
    """Every injected fragment must reconstruct from the hashed UTF-8 origin."""
    fragments = []
    for name, text in parts.items():
        key = {"ENGINE": "coordinator", "REQUEST_CONTEXT": "coordinator",
            "CONSUMPTION": "coordinator", "ROTATION_RECEIPTS": "wb_manager", "LIVE_PARSE": "coordinator",
            "WB_MANAGER": "wb_manager", "WB_GATE": "wb_gate", "WB_TOKEN": "wb_flow",
            "WB_SUMMARY": "wb_summary", "TRAE_SUMMARY": "trae_summary",
            "WIRE_REPLY": "trae_wire", "WIRE_FAILURE": "trae_wire"}[name]
        source = sources[key]
        # Reply currently has the same bytes in TWO production declarations.
        # Provenance is explicit; count repeated embedded bytes honestly.
        if source.count(text) != 1 or program.count(text) < 1:
            raise ValueError("fragment origin/injection missing or ambiguous: " + name)
        start = source.index(text)
        origin = source.encode()
        offset = len(source[:start].encode())
        length = len(text.encode())
        if origin[offset:offset + length] != text.encode():
            raise ValueError("UTF-8 origin reconstruction failed: " + name)
        fragments.append(dict(name=name, kind="runtime-extraction-not-yet-execution",
            path=PATHS[key], start_byte=offset, length_bytes=length,
            start_line=source[:start].count("\n") + 1,
            sha256=digest(text), injected_count=program.count(text)))
    report = dict(schema=1,
        boundary="Only extracted scheduler/parsers/OAuth manager/gate/receipts are eligible for fixture execution; HTTP, factory, QuotaStore and app lifecycle are STATIC-ONLY. Extraction is NOT Swift execution.",
        sources=[dict(path=PATHS[k], sha256=digest(v), bytes=len(v.encode())) for k, v in sources.items()],
        fragments=fragments,
        fixture=dict(path=str(FIXTURE.relative_to(ROOT)), sha256=digest(FIXTURE.read_text())),
        harness=dict(path="NativeBalanceLiveRefreshRegression.swift", sha256=digest(program)),
        runner=dict(path="scripts/test_native_balance_live_refresh.py", sha256=digest(Path(__file__).read_text())))
    target = output / "source-extraction-manifest.json"
    target.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    return target


def verify_manifest(manifest, program):
    data = json.loads(manifest.read_text())
    for source in data["sources"]:
        raw = (ROOT / source["path"]).read_bytes()
        if hashlib.sha256(raw).hexdigest() != source["sha256"] or len(raw) != source["bytes"]:
            raise ValueError("source changed since manifest: " + source["path"])
    for fragment in data["fragments"]:
        raw = (ROOT / fragment["path"]).read_bytes()
        text = raw[fragment["start_byte"]:fragment["start_byte"] + fragment["length_bytes"]]
        if hashlib.sha256(text).hexdigest() != fragment["sha256"] or program.encode().count(text) != fragment["injected_count"]:
            raise ValueError("fragment cannot be rebuilt: " + fragment["name"])
    if digest(program) != data["harness"]["sha256"]:
        raise ValueError("harness hash mismatch")
    if digest(FIXTURE.read_text()) != data["fixture"]["sha256"]:
        raise ValueError("fixture changed since manifest")
    if digest(Path(__file__).read_text()) != data["runner"]["sha256"]:
        raise ValueError("runner changed since manifest")
    recovered = {}
    for fragment in data["fragments"]:
        raw = (ROOT / fragment["path"]).read_bytes()
        recovered[fragment["name"]] = raw[fragment["start_byte"]:
            fragment["start_byte"] + fragment["length_bytes"]].decode("utf-8")
    if build(recovered, FIXTURE.read_text()) != program:
        raise ValueError("harness cannot be rebuilt from manifest sources + fixture")


@dataclass(frozen=True)
class Mutation:
    name: str
    source: str
    old: str
    new: str
    assertion: str


def mutated(values, mutation):
    result = dict(values)
    if result[mutation.source].count(mutation.old) != 1:
        raise ValueError("mutation anchor not unique: " + mutation.name)
    result[mutation.source] = result[mutation.source].replace(mutation.old, mutation.new, 1)
    return result


def runtime_cases(template):
    main = declaration(template, "static func main()")
    cases = re.findall(r'await run\("([^"\n]+)", (\w+)\)', main)
    names = [name for name, _ in cases]
    if len(names) < 35 or len(set(names)) != len(names):
        raise ValueError("runtime registration missing or duplicated")
    for _, function in cases:
        declaration(template, "static func " + function + "()")
    if any(m.assertion not in names for m in runtime_mutations()):
        raise ValueError("runtime mutant targets an unregistered case")
    return names


def accepted_run(result, assertion=None):
    output = result.stdout + "\n" + result.stderr
    if assertion is not None:
        failures = re.findall(r"^FAIL runtime: (.*?):", output, re.M)
        return (result.returncode == 1 and failures == [assertion]
            and re.search(r"^SUMMARY runtime: 0 PASS, 1 FAIL$", output, re.M) is not None)
    cases = runtime_cases(FIXTURE.read_text())
    passes = re.findall(r"^PASS runtime: (.+)$", output, re.M)
    summary = re.search(r"^SUMMARY runtime: (\d+) PASS, 0 FAIL$", output, re.M)
    return (result.returncode == 0 and summary is not None
        and int(summary[1]) == len(cases) and passes == cases
        and not re.search(r"^FAIL runtime:", output, re.M))


def run_swift(swiftc, parts, template, output, mutations):
    def compile_program(name, values):
        path = output / (name + ".swift")
        binary = output / name
        path.write_text(build(values, template))
        compile_result = subprocess.run([swiftc, "-parse-as-library", str(path), "-o", str(binary)],
            capture_output=True, text=True, timeout=180)
        (output / (name + ".compile.stdout")).write_text(compile_result.stdout)
        (output / (name + ".compile.stderr")).write_text(compile_result.stderr)
        if compile_result.returncode != 0:
            print("FAIL compile (NOT mutant kill): " + name)
            print(compile_result.stderr)
            return None
        print("PASS compile: " + name)
        return binary

    binary = compile_program("baseline", parts)
    if binary is None:
        return False
    result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=45)
    (output / "baseline.runtime.stdout").write_text(result.stdout)
    (output / "baseline.runtime.stderr").write_text(result.stderr)
    print(result.stdout, end="")
    if not accepted_run(result):
        print(result.stderr)
        return False
    success = True
    for mutation in mutations:
        values = mutated(parts, mutation)
        binary = compile_program("mutant-" + mutation.name, values)
        if binary is None:
            success = False
            continue
        result = subprocess.run([str(binary), "--case", mutation.assertion], capture_output=True, text=True, timeout=45)
        (output / (mutation.name + ".runtime.stdout")).write_text(result.stdout)
        (output / (mutation.name + ".runtime.stderr")).write_text(result.stderr)
        killed = accepted_run(result, mutation.assertion)
        print(("PASS" if killed else "FAIL") + " runtime mutant: " + mutation.name +
              " (compiled; expected assertion: " + mutation.assertion + ")")
        success &= killed
    return success


def verify_compile_failure_protocol(parts, template, output):
    """Python-only simulation: a mutant compiler error must fail the gate.

    Even forged runtime output from the compiler cannot become a runtime kill.
    This runs NO compiler or Swift binary and is not semantic coverage.
    """
    directory = output / "runner-protocol-simulation"
    directory.mkdir(exist_ok=True)
    mutation = runtime_mutations()[0]
    cases = runtime_cases(template)
    baseline = "".join("PASS runtime: " + name + "\n" for name in cases)
    baseline += f"SUMMARY runtime: {len(cases)} PASS, 0 FAIL\n"
    forged = "FAIL runtime: " + mutation.assertion + ": compiler output\nSUMMARY runtime: 0 PASS, 1 FAIL\n"
    results = [subprocess.CompletedProcess([], 0, "", ""),
        subprocess.CompletedProcess([], 0, baseline, ""),
        subprocess.CompletedProcess([], 1, forged, "error: undefined type")]
    log = io.StringIO()
    with patch.object(subprocess, "run", side_effect=results) as process, contextlib.redirect_stdout(log):
        accepted = run_swift("offline-compiler-simulation", parts, template, directory, (mutation,))
    (directory / "protocol.log").write_text(log.getvalue())
    if accepted or process.call_count != 3 or "PASS runtime mutant:" in log.getvalue():
        raise ValueError("mutant compilation failure counted as runtime kill")
    print("PASS runner protocol simulation: mutant compile failure fails gate; 0 actual Swift processes")


def extract(s):
    return {name: declaration(s[source], needle) for name, source, needle in (
        ("ENGINE", "coordinator", "final class NativeBalanceRefreshCoordinator"),
        ("REQUEST_CONTEXT", "coordinator", "struct NativeBalanceRequestContext:"),
        ("CONSUMPTION", "coordinator", "struct NativeBalanceConsumption"),
        ("ROTATION_RECEIPTS", "wb_manager", "final class WorkBuddyOAuthRotationReceipts"),
        ("WB_MANAGER", "wb_manager", "final class WorkBuddyChinaOAuthManager"),
        ("WB_GATE", "wb_gate", "final class WorkBuddyOAuthCredentialGate"),
        ("WB_TOKEN", "wb_flow", "struct Token:"),
        ("LIVE_PARSE", "coordinator", "static func parse(_ context:"),
        ("WB_SUMMARY", "wb_summary", "struct WorkBuddyCreditSummary:"),
        ("TRAE_SUMMARY", "trae_summary", "struct TraeCreditSummary:"),
        ("WIRE_REPLY", "trae_wire", "struct Reply:"),
        ("WIRE_FAILURE", "trae_wire", "enum Failure:"),
    )}


def contracts(p, s):
    c = code_mask(s["coordinator"])
    engine = code_mask(p["ENGINE"])
    due = method(s["store"], "func refreshIfDue(")
    refresh = method(s["store"], "func refresh(instanceId:")
    tick = method(s["store"], "private func refreshDue(")
    context = code_mask(p["REQUEST_CONTEXT"])
    perform = method(p["ENGINE"], "private func perform(")
    decision = method(p["ENGINE"], "private func decision(")
    schedule = method(p["ENGINE"], "private func schedule(")
    valid = method(p["ENGINE"], "private func valid(")
    recovery = method(p["ENGINE"], "private func recoveryIdentity(")
    proof = method(p["ENGINE"], "static func permitsWorkBuddyRenewal(")
    start = method(p["ENGINE"], "private func start(")
    begin = method(p["ENGINE"], "func beginCheckIn(")
    end = method(p["ENGINE"], "func endCheckIn(")
    finish = method(p["ENGINE"], "func requestFinished(")
    fast = method(p["ENGINE"], "func refreshIfDue(")
    native_refresh = method(p["ENGINE"], "func refresh(instanceId:")
    live = method(s["coordinator"], "@MainActor static var live:")
    prepare = method(s["coordinator"], "static func prepare(")
    # Restrict bracketing to the WB arm: TRAE's later snapshot must never
    # accidentally satisfy a missing WB post-acquisition snapshot.
    wb_prepare = prepare.partition("case .workBuddy(let region):")[2].partition("case .trae:")[0]
    send = method(s["coordinator"], "static func send(")
    snapshot = method(s["coordinator"], "private static func snapshot(")
    fingerprint = method(s["coordinator"], "static func validatePrepared(")
    capture = method(s["openai"], "private static func captureNativeBalanceRequest(")
    transport_finish = method(s["openai"], "private static func finishNativeBalanceRequest(")
    raw = method(s["openai"], "private func streamRaw(")
    stream = method(s["openai"], "private func streamMessage(")
    nonstream = method(s["openai"], "func sendMessage(")
    lines = method(s["openai"], "private static func responseLines(")
    opener = method(s["openai"], "private func openStream(")
    capture_call = "let consumption = try await Self.captureNativeBalanceRequest("
    stream_open = "(session, byteStream, response, trace) = try await openStream(request)"
    finish_call = "await Self.finishNativeBalanceRequest(consumption)"
    pump_finish = "await Self.finishNativeBalanceRequest(nativeConsumption)"
    chat_builder = method(s["openai"], "private func buildChatCompletionsRequest(")
    responses_builder = method(s["openai"], "private func buildResponsesAPIRequest(")
    wb_factory = method(s["factory"], "static func makeWorkBuddyProvider(")
    trae_factory = method(s["factory"], "static func makeTraeProvider(")
    no_io = ("Keychain", "SecItem", "URLSession", "validAccessToken", "dependencies.prepare", "dependencies.transport")
    return {
        "extraction.complete": all(balanced(value) for value in p.values()),
        "context.credential-free-canonical": all(token in context for token in (
            "instance.isEnabled", "instance.credentialType == .oauth", "instance.effectiveCustomBaseURL == nil",
            "case .workBuddyChina", "case .workBuddyAI", "case .trae:", "default: return nil",
            "NativeBalanceConfigurationGate.generation(instance.id)")) and not any(x in context for x in no_io),
        "scheduler.chat-dirty-debounce": ordered(finish, "guard dependencies.current(consumption)",
            "state.dirty &+= 1", "schedule(") and "delay: debounce" in finish,
        "scheduler.fast-gate-no-credentials": all(x in fast for x in (
            "foregroundLease != nil", "checkIns[instanceId] == nil", "decision(state, forced: false)", "schedule("))
            and not any(x in fast + decision for x in no_io),
        "scheduler.backoff-before-ttl": ordered(decision, "state.retryAfter", "!forced", "state.dirty == state.clean", "state.freshUntil"),
        "scheduler.singleflight-before-force": ordered(native_refresh, "if let flight = flights[instanceId]",
            "return await flight.task.value", "decision(state, forced: forced)")
            and "withTaskCancellationHandler" not in native_refresh,
        "scheduler.followup-generation": "state.clean = generation" in perform
            and "state.dirty != state.clean" in perform and "if succeeded," in perform
            and "schedule(instanceId, delay: debounce)" in perform,
        "scheduler.exact-flight-cleanup": "if flights[instanceId]?.id == id { flights[instanceId] = nil }" in perform
            and "await dependencies.unregister(identity, id)" in perform,
        "scheduler.foreground-checkin-identity-fences": all(x in valid for x in (
            "!Task.isCancelled", "foregroundLease == lease", "checkIns[identity.instanceId] == nil",
            "flights[identity.instanceId]?.id == id", "dependencies.current(identity)")),
        "scheduler.checkin-exact-lease": ordered(begin, "checkIns[instanceId] = lease", "cancelScheduled(instanceId)", "revoke(instanceId)")
            and ordered(end, "guard checkIns[instanceId] == lease", "checkIns[instanceId] = nil", "schedule("),
        "scheduler.post-await-fingerprint-and-ticket": ordered(perform, "dependencies.begin(identity)",
            "dependencies.prepare(identity)", "requireValid(identity", "dependencies.validatePrepared(identity, prepared)",
            "dependencies.transport(prepared.request)", "requireValid(identity",
            "dependencies.validatePrepared(identity, prepared)", "dependencies.parse(", "dependencies.observe(ticket,")
            and "fresh.fingerprint == prepared.fingerprint" in fingerprint,
        "scheduler.no-failure-autopoll": "while " not in schedule + perform
            and "if succeeded," in perform and "min(300.0," in perform,
        "live.readonly-allowlist-no-claim": all(x in s["coordinator"] for x in (
            '"/billing/meter/get-user-resource-summary"', '"https://www.codebuddy.cn"',
            '"https://www.workbuddy.ai"', "TraeCreditProtocol.request(credential:"))
            and "allowed.contains(url.absoluteString)" in send and 'request.httpMethod == "POST"' in s["coordinator"]
            and not any(x in c for x in (".dailyCheckIn", ".claim", ".trial", "TraeCheckInProtocol.request(",
                "WorkBuddyCheckInStore.shared", "TraeCheckInStore.shared")),
        "live.ephemeral-no-secrets-persistence": all(x in c for x in (
            "URLSessionConfiguration.ephemeral", "config.urlCache = nil", "config.httpCookieStorage = nil",
            "config.urlCredentialStorage = nil", "config.httpShouldSetCookies = false", "completionHandler(nil)"))
            and not any(x in c for x in ("UserDefaults", "logger.", "print(", ".write(to:")),
        "live.off-main-tuple-and-registration": snapshot.count("Task.detached") == 2
            and method(s["coordinator"], "static func register(").count("Task.detached") == 2
            and method(s["coordinator"], "static func unregister(").count("Task.detached") == 2
            and ordered(wb_prepare, "let before = await snapshot(identity)",
                "guard current(identity), matches(before, identity)",
                "workBuddyCredentials.validAccessToken(",
                "saved = await snapshot(identity)", "matches(saved, identity)",
                "saved.values.first == token"),
        "renewal.typed-prepare-only-proof": all(x in prepare for x in (
            "NativeBalanceRefreshCoordinator.Preparation", "permitsWorkBuddyRenewal(",
            "identity.nativeFence.isCurrent", "matches(saved, identity)", "saved.values.first == token",
            "return .workBuddyRenewed(fresh)", "identity.sameAccount(as: fresh)"))
            and all(x in proof for x in ("newStamp == oldStamp + 1", "token != before[0]",
                "Array(before[4...6]) == Array(after[4...6])", "newExpiry > max(oldExpiry, now.timeIntervalSince1970)")),
        "renewal.actual-rotation-receipt-required": "guard committedRotation," in proof
            and "committedRotation: WorkBuddyChinaOAuthManager.rotationReceipts.contains(identity.instanceId," in prepare
            and "nonisolated static let rotationReceipts = WorkBuddyOAuthRotationReceipts()" in code_mask(p["WB_MANAGER"])
            and ordered(code_mask(p["WB_MANAGER"]), "let before = cache.cheapCredentialStamp(for: id)",
                "ProviderKeychainHelper.writeWorkBuddyOAuthRotation(values, instanceId: id,",
                "let after = cache.cheapCredentialStamp(for: id)",
                "WorkBuddyChinaOAuthManager.rotationReceipts.record(id, before: before, after: after)"),
        "renewal.shared-manager-no-private-flight":
            "private static let workBuddyCredentials = WorkBuddyChinaOAuthManager.shared" in c
            and "WorkBuddyChinaOAuthManager(" not in c
            and "WorkBuddyChinaOAuthManager.shared.validAccessToken(" in code_mask(s["factory"]),
        "renewal.real-manager-atomic-default-sink": ordered(method(p["WB_MANAGER"], "private func performRefresh("),
            "gate.commit(stamp, write:", "guard read(instanceId) == credentials", "persist(instanceId, rotation,")
            and "let before = cache.cheapCredentialStamp(for: id)" in code_mask(p["WB_MANAGER"])
            and "let after = cache.cheapCredentialStamp(for: id)" in code_mask(p["WB_MANAGER"]),
        "renewal.real-manager-shared-singleflight": ordered(method(p["WB_MANAGER"], "func validAccessToken("),
            "if let existing = refreshTasks[instanceId], existing.stamp == stamp {", "try await existing.task.value",
            "refreshTasks[instanceId]?.task.cancel()", "refreshTasks[instanceId] = Flight(")
            and "withTaskCancellationHandler" not in method(p["WB_MANAGER"], "func validAccessToken("),
        "renewal.receipts-credential-free-exact-pair": all(x in code_mask(p["ROTATION_RECEIPTS"]) for x in (
            "NSLock()", "[String: (before: UInt64, after: UInt64)]", "receipt.before == before && receipt.after == after"))
            and not any(x in p["ROTATION_RECEIPTS"] for x in ("accessToken", "refreshToken", "values", "Keychain")),
        "renewal.real-manager-fixture-and-default-route": all(x in FIXTURE.read_text() for x in (
            'await run("real manager coalesces chat and billing renewal", managerConcurrent)',
            'await run("real manager default persist records renewal receipt", managerDefaultReceipt)',
            'await run("real manager manual ABA cannot forge receipt", managerManualABA)',
            "production-default-persist -> FAKE ProviderKeychainHelper", "await h.joined()")),
        "renewal.same-lease-account-and-exact-flight": all(x in recovery for x in (
            "!Task.isCancelled", "foregroundLease == lease", "checkIns[old.instanceId] == nil",
            "flights[old.instanceId]?.id == id", "case .workBuddy = old.context.kind",
            "renewed.credentialStamp == old.credentialStamp + 1", "old.sameAccount(as: renewed)",
            "let fresh = currentIdentity(old.instanceId)", "fresh.sameIdentity(as: renewed)", "dependencies.current(fresh)")),
        "renewal.bounded-fresh-flight-retains-dirty-backoff": all(x in perform for x in (
            "case .workBuddyRenewed(let fresh):", "renewed = fresh",
            "if let renewed, allowPreparationRecovery, !registered,", "state.dirty != state.clean",
            "recoveryIdentity(identity, renewed: renewed, id: id, lease: lease)",
            "dependencies.observe(ticket, nil, nil)", "let replacement = State(fresh)",
            "replacement.dirty = state.dirty", "replacement.clean = state.clean",
            "replacement.failures = state.failures", "replacement.retryAfter = state.retryAfter",
            "return await start(fresh, state: replacement, lease: lease, allowPreparationRecovery: false)"))
            and "let id = UUID(), generation = state.dirty" in start
            and "dependencies.begin(identity)" in perform
            and "while " not in start + perform,
        "renewal.fixture-registered-without-external-rescue":
            "coordinator.refresh(" not in method(FIXTURE.read_text(), "static func renewalAlone()")
            and all(name in FIXTURE.read_text() for name in (
                'await run("renewal alone rescues dirty read", renewalAlone)',
                'await run("continuous renewal recovery is bounded", continuousRenewal)',
                'await run("renewal respects all revocation fences", renewalRevocations)',
                'await run("renewal rejects old reply without restamping", renewalOldReply)')),
        "live.exact-production-observation-seam": all(x in live for x in (
            "NativeBalanceLive.current(identity)", "QuotaStore.shared.beginNativeBalanceObservation(",
            "QuotaStore.shared.observeNativeBalance($0, remaining: $1, validBefore: $2)")),
        "store.native-before-inactive": ordered(due, "NativeBalanceRefreshCoordinator.shared.refreshIfDue(",
            "capability(for: d).active") and ordered(refresh,
            "NativeBalanceRefreshCoordinator.shared.refresh(instanceId:", "guard adapter.capability(for: d).active"),
        "store.foreground-native-selection": "NativeBalanceRequestContext.make(instance: instance) != nil" in tick
            and "NativeBalanceRefreshCoordinator.shared.becameActive()" in method(s["store"], "private func becameActive(")
            and "NativeBalanceRefreshCoordinator.shared.resignedActive()" in method(s["store"], "private func resignedActive("),
        "store.checkin-interlocks": all("NativeBalanceRefreshCoordinator.shared." + call in code_mask(s[key])
            for key in ("wb_store", "trae_store") for call in ("beginCheckIn(", "endCheckIn(")),
        "factory.native-context-installed": all("provider.nativeBalanceContext = NativeBalanceRequestContext.make(instance: instance)" in value
            for value in (wb_factory, trae_factory)),
        "transport.stable-token-metadata": all("QuotaObservationSink.credentialForRequest(" in value
            and "nativeContext?.instanceId" in value and "credentialStamp: acquired.stamp" in value
            for value in (chat_builder, responses_builder))
            and "let nativeContext = nativeBalanceContext" in raw
            and "quotaCredentialStamp = acquired.stamp" in raw,
        "transport.capture-before-real-send": all(ordered(value, capture_call, stream_open) for value in (raw, stream))
            and ordered(opener, "let session = makeStreamingSession(", "try await session.bytes(for: request, delegate: trace)",
                "return (session, bytes, response, trace)")
            and ordered(nonstream, capture_call, "try await NetworkSessionFactory.plain(tag: networkTag).data(for: prepared.request)")
            and "NativeBalanceRefreshCoordinator.shared.captureRequest(" in capture,
        "transport.stream-producer-owns-finish": all(ordered(value,
                "let dataTask = byteStream.task", "Self.responseLines(byteStream,", "nativeConsumption: consumption, continuation: ",
                "continuation.onTermination", "LLMCancelGate.shared.enqueue(", "afterHandshakeOf: dataTask)",
                "dataTask.cancel()", "session.finishTasksAndInvalidate()")
            and "finishNativeBalanceRequest" not in value.partition("let dataTask = byteStream.task")[2]
            for value in (raw, stream))
            and ordered(lines, "Task {", "for try await line in bytes.lines", "continuation.finish(throwing: translationError ?? error)", pump_finish)
            and lines.count(pump_finish) == 1 and "continuation.onTermination" not in lines,
        # openStream owns session setup; callers still finish open failures,
        # failed error-body reads and completed HTTP errors before any retry.
        "transport.errors-retries-unconditional-finish": all(value.count(finish_call) == 3
            and ordered(value, stream_open, "catch {", finish_call, "throw error", "for try await line in byteStream.lines",
                "catch {", finish_call, "throw error", finish_call, "if statusCode == 401", "retryUnauthorized: false")
            for value in (raw, stream))
            and ordered(nonstream, ".data(for: prepared.request)", "catch {", finish_call, "throw error", finish_call)
            and nonstream.count(finish_call) == 2
            and "MainActor.run" in transport_finish and "Task.isCancelled" not in transport_finish
            and "NativeBalanceRefreshCoordinator.shared.requestFinished(consumption)" in transport_finish,
        "project.registered": s["project"].count("NativeBalanceRefreshCoordinator.swift") >= 4,
    }


def static_mutations(s):
    return (
        Mutation("billing-private-manager-restored", "coordinator", "private static let workBuddyCredentials = WorkBuddyChinaOAuthManager.shared", "private static let workBuddyCredentials = WorkBuddyChinaOAuthManager()", "renewal.shared-manager-no-private-flight"),
        Mutation("shared-default-receipt-removed", "wb_manager", "WorkBuddyChinaOAuthManager.rotationReceipts.record(id, before: before, after: after)", "_ = (id, before, after)", "renewal.actual-rotation-receipt-required"),
        Mutation("manager-singleflight-bypassed", "wb_manager", "if let existing = refreshTasks[instanceId], existing.stamp == stamp {", "if let existing = refreshTasks[instanceId], existing.stamp == stamp, false {", "renewal.real-manager-shared-singleflight"),
        Mutation("manager-commit-compare-removed", "wb_manager", "guard read(instanceId) == credentials else { return false }", "guard true else { return false }", "renewal.real-manager-atomic-default-sink"),
        Mutation("receipt-after-stamp-unchecked", "wb_manager", "receipt.before == before && receipt.after == after", "receipt.before == before", "renewal.receipts-credential-free-exact-pair"),
        Mutation("wb-before-snapshot-removed", "coordinator", "let before = await snapshot(identity)", "let before = missingSnapshot(identity)", "live.off-main-tuple-and-registration"),
        Mutation("wb-after-snapshot-removed", "coordinator", "saved = await snapshot(identity)\n            try Task.checkCancellation()", "saved = missingSnapshot(identity)\n            try Task.checkCancellation()", "live.off-main-tuple-and-registration"),
        Mutation("wb-registration-on-main", "coordinator", "return await Task.detached {\n                WorkBuddyOAuthCredentialGate.shared.register", "return await Task {\n                WorkBuddyOAuthCredentialGate.shared.register", "live.off-main-tuple-and-registration"),
        Mutation("dirty-not-incremented", "coordinator", "state.dirty &+= 1\n        schedule", "state.dirty &+= 0\n        schedule", "scheduler.chat-dirty-debounce"),
        Mutation("custom-endpoint-accepted", "coordinator", "instance.effectiveCustomBaseURL == nil", "true", "context.credential-free-canonical"),
        Mutation("no-backoff", "coordinator", "if let until = state.retryAfter, until > now { return .backoff(until: until) }", "if false { return .allowed }", "scheduler.backoff-before-ttl"),
        Mutation("new-dirty-marked-clean", "coordinator", "state.clean = generation", "state.clean = state.dirty", "scheduler.followup-generation"),
        Mutation("unscoped-cleanup", "coordinator", "if flights[instanceId]?.id == id { flights[instanceId] = nil }", "flights[instanceId] = nil", "scheduler.exact-flight-cleanup"),
        Mutation("background-lease-ignored", "coordinator", "foregroundLease == lease && checkIns", "foregroundLease != nil && checkIns", "scheduler.foreground-checkin-identity-fences"),
        Mutation("stale-checkin-end", "coordinator", "guard checkIns[instanceId] == lease else { return }", "guard true else { return }", "scheduler.checkin-exact-lease"),
        Mutation("allow-any-readonly-url", "coordinator", "allowed.contains(url.absoluteString)", "true", "live.readonly-allowlist-no-claim"),
        Mutation("persistent-session", "coordinator", "URLSessionConfiguration.ephemeral", "URLSessionConfiguration.default", "live.ephemeral-no-secrets-persistence"),
        Mutation("native-picker-dispatch-removed", "store", "NativeBalanceRefreshCoordinator.shared.refreshIfDue(instanceId: instanceId, reason: reason)", "removedNativeDispatch(instanceId: instanceId, reason: reason)", "store.native-before-inactive"),
        Mutation("foreground-native-route-removed", "store", "NativeBalanceRequestContext.make(instance: instance) != nil", "false", "store.foreground-native-selection"),
        Mutation("send-capture-removed", "openai", "NativeBalanceRefreshCoordinator.shared.captureRequest(", "removedNativeCapture(", "transport.capture-before-real-send"),
        Mutation("finish-dirty-removed", "openai", "NativeBalanceRefreshCoordinator.shared.requestFinished(consumption)", "removedNativeFinish(consumption)", "transport.errors-retries-unconditional-finish"),
        Mutation("stream-pump-finish-removed", "openai", "await Self.finishNativeBalanceRequest(nativeConsumption)", "_ = nativeConsumption", "transport.stream-producer-owns-finish"),
        Mutation("renewal-recovery-unbounded", "coordinator", "allowPreparationRecovery: false)", "allowPreparationRecovery: true)", "renewal.bounded-fresh-flight-retains-dirty-backoff"),
        Mutation("renewal-account-fence-removed", "coordinator", "old.sameAccount(as: renewed),", "true,", "renewal.same-lease-account-and-exact-flight"),
        Mutation("renewal-commit-proof-removed", "coordinator", "guard committedRotation,", "guard true,", "renewal.actual-rotation-receipt-required"),
        Mutation("renewal-proof-accepts-generic", "coordinator", "token != before[0],", "true,", "renewal.typed-prepare-only-proof"),
    )


def runtime_mutations():
    return (
        Mutation("real-manager-singleflight-disabled", "WB_MANAGER", "if let existing = refreshTasks[instanceId], existing.stamp == stamp {", "if let existing = refreshTasks[instanceId], existing.stamp == stamp, false {", "real manager coalesces chat and billing renewal"),
        Mutation("real-manager-default-receipt-removed", "WB_MANAGER", "WorkBuddyChinaOAuthManager.rotationReceipts.record(id, before: before, after: after)", "_ = (id, before, after)", "real manager default persist records renewal receipt"),
        Mutation("renewal-rescue-disabled", "ENGINE", "if let renewed, allowPreparationRecovery, !registered,", "if let renewed, false, !registered,", "renewal alone rescues dirty read"),
        Mutation("renewal-rescue-unbounded", "ENGINE", "allowPreparationRecovery: false)", "allowPreparationRecovery: true)", "continuous renewal recovery is bounded"),
        Mutation("renewal-rotation-receipt-removed", "ENGINE", "guard committedRotation,", "guard true,", "renewal proof rejects unexplained generic changes"),
        Mutation("renewal-generic-proof-removed", "ENGINE", "newStamp == oldStamp + 1,", "newStamp >= oldStamp + 1,", "renewal proof rejects unexplained generic changes"),
        Mutation("renewal-backoff-history-lost", "ENGINE", "replacement.failures = state.failures", "replacement.failures = 0", "renewal preserves failure backoff"),
        Mutation("clean-new-generation", "ENGINE", "state.clean = generation", "state.clean = state.dirty", "read overlapping consumption follows up"),
        Mutation("dirty-obeys-ttl", "ENGINE", "if !forced, state.dirty == state.clean, let until", "if !forced, let until", "dirty bypasses success TTL"),
        Mutation("failure-backoff-bypassed", "ENGINE", "if let until = state.retryAfter, until > now { return .backoff(until: until) }", "if false { return .allowed }", "dirty and forced respect failure backoff"),
        Mutation("old-cleanup-clears-new", "ENGINE", "if flights[instanceId]?.id == id { flights[instanceId] = nil }", "flights[instanceId] = nil", "old cleanup preserves replacement flight"),
        Mutation("wrong-checkin-end-releases", "ENGINE", "guard checkIns[instanceId] == lease else { return }", "guard true else { return }", "checkin exact lease revokes preclaim read"),
        Mutation("external-tuple-unchecked", "ENGINE", "guard try await dependencies.validatePrepared(identity, prepared) else { throw CancellationError() }", "guard true else { throw CancellationError() }", "external fingerprint change rejects reply"),
        Mutation("parser-expiry-ignored", "ENGINE", "state.freshUntil = balance.validBefore.map { min($0, ttl) } ?? ttl", "state.freshUntil = ttl", "scheduler retains strict parser validity"),
        Mutation("forced-obeys-ttl", "ENGINE", "if !forced, state.dirty == state.clean, let until", "if true, state.dirty == state.clean, let until", "forced TTL clears old amount on failure"),
        Mutation("joiner-cancels-shared", "ENGINE", "return await flight.task.value", "let sharedTask = flight.task\n            return await withTaskCancellationHandler(operation: { await sharedTask.value }, onCancel: { sharedTask.cancel() })", "cancelled waiter preserves shared task"),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--static-only", action="store_true", help="never invoke Swift; emit extraction and static controls only")
    mode.add_argument("--require-swift", action="store_true", help="fail with exit 1 unless extraction compiles and all runtime cases/mutants pass")
    parser.add_argument("--emit-dir", type=Path, help="retain generated source, origin manifest, compile/runtime logs")
    args = parser.parse_args()
    output = args.emit_dir or Path(tempfile.mkdtemp(prefix="native-balance-live-refresh-"))
    output.mkdir(parents=True, exist_ok=True)
    try:
        sources = {key: (ROOT / path).read_text() for key, path in PATHS.items()}
        template = FIXTURE.read_text()
        parts = extract(sources)
        program = build(parts, template)
        (output / "NativeBalanceLiveRefreshRegression.swift").write_text(program)
        manifest = write_manifest(sources, parts, program, output)
        verify_manifest(manifest, program)
        print("PASS extraction: byte-exact origin/UTF-8/hash rebuild (NOT Swift execution)")
        baseline = contracts(parts, sources)
        for name, passed in baseline.items():
            print(("PASS" if passed else "FAIL") + " STATIC-ONLY: " + name)
        if not all(baseline.values()):
            return 1
        for mutation in static_mutations(sources):
            changed = mutated(sources, mutation)
            checked = contracts(extract(changed), changed)
            if checked[mutation.assertion]:
                raise ValueError("STATIC negative control survived: " + mutation.name)
            print("PASS STATIC-ONLY negative control: " + mutation.name + " -> " + mutation.assertion)
        # Validate every semantic mutant anchor even on hosts without swiftc.
        # This proves only extraction readiness, NEVER compilation/mutant kills.
        for mutation in runtime_mutations():
            build(mutated(parts, mutation), template)
        print(f"PASS extraction readiness: {len(runtime_mutations())} semantic mutant anchors (NOT compiled; NOT kills)")
        # Verify manifest rejection and process-result protocol independently.
        wrong = json.loads(manifest.read_text())
        wrong["fragments"][0]["start_byte"] += 1
        negative = output / "manifest-negative-control.json"
        negative.write_text(json.dumps(wrong))
        try:
            verify_manifest(negative, program)
        except ValueError:
            print("PASS STATIC-ONLY negative control: tampered source offset rejected")
        else:
            raise ValueError("tampered manifest accepted")
        failed = subprocess.CompletedProcess([], 1, "SUMMARY runtime: 23 PASS, 0 FAIL\n", "")
        compiler_error = subprocess.CompletedProcess([], 1, "", "error: undefined type")
        if accepted_run(failed) or accepted_run(compiler_error, "dirty bypasses success TTL"):
            raise ValueError("unsuccessful/compile error result accepted as pass/kill")
        print("PASS runner protocol: nonzero success banner and compiler diagnostics rejected")
        print(f"PASS fixture registration: {len(runtime_cases(template))} unique cases; all semantic mutant targets registered (NOT executed)")
        verify_compile_failure_protocol(parts, template, output)
        print("EMIT " + str(output))
        swiftc = shutil.which("swiftc")
        if args.static_only:
            print("SKIP runtime: explicit --static-only; 0 Swift compilations, 0 runtime cases, 0 semantic kills")
            return 0
        if not swiftc:
            print("FAIL runtime: swiftc unavailable" if args.require_swift else "SKIP runtime: swiftc unavailable")
            print("0 Swift compilations, 0 runtime cases, 0 semantic mutant kills; full SDK remains unverified")
            return 1 if args.require_swift else 0
        verify_manifest(manifest, program)
        return 0 if run_swift(swiftc, parts, template, output, runtime_mutations()) else 1
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        print("FAIL regression infrastructure (NOT mutant kill): " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
