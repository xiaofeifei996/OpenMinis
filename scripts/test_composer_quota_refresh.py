#!/usr/bin/env python3
"""Data-side composer quota regression, without app/credential/network access.

Production declarations are injected unchanged into a Foundation-only fixture.
The thin store is NOT the production QuotaStore lifecycle: fetch/Combine wiring
is checked structurally, while real read/fence/expiry methods run in the harness.
--static-only never compiles; --require-swift fails closed without swiftc.
"""
import argparse
import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

# Tracked, standard-library-only lexical extraction utility; no UI test import.
from test_prompt_rewrite_regression import code_mask, declaration

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "scripts/fixtures/ComposerQuotaRefreshRegression.swift"
PATHS = {
    "vm": "src/ios/Agent/Chat/AIChatViewModel.swift",
    "context": "src/ios/Agent/Chat/AIChatViewModel+ContextUsage.swift",
    "store": "src/ios/Providers/Quota/QuotaStore.swift",
    "adapters": "src/ios/Providers/Quota/QuotaAdapters.swift",
    "provider": "src/ios/Providers/ProviderInstance.swift",
    "config": "src/ios/Providers/ProviderConfigStore.swift",
    "anthropic": "src/ios/Providers/Anthropic/OAuthHTTPClient.swift",
    "openai": "src/ios/Providers/OpenAI/OpenAIProvider.swift",
    "models": "src/ios/Agent/Chat/ChatModels.swift",
    "quota_models": "src/ios/Providers/Quota/QuotaModels.swift",
    "rules": "src/ios/Providers/Quota/QuotaRules.swift",
    "display": "src/ios/Providers/Quota/QuotaPersistence.swift",
}
VM_METHODS = {
    "REFRESH": "func refreshComposerQuotaHint(",
    "SCHEDULE": "func scheduleComposerQuotaExpiry(",
    "ENTRY": "func composerQuotaEntry(",
    "PART": "func composerQuotaPart(",
}
STORE_METHODS = {
    "VIEW": "func modelView(",
    "EXPIRY": "func nextModelViewExpiry(",
    "NEXT": "static func nextExpiry(",
    "VALIDATED": "private func credentialIsValidated(",
    "CURRENT": "private func fetchIsCurrent(",
    "FLIGHT": "private struct FlightKey:",
    "DESCRIPTOR_MAP": "static func descriptor(for instance:",
}
DISPLAY_TYPES = ("QuotaFormat", "QuotaPickerHintRules", "QuotaComposerHintRules",
                 "QuotaTone", "QuotaToneRules", "QuotaLevel", "QuotaLevelRules")


def extract(s):
    p = {k: declaration(s["context"], v) for k, v in VM_METHODS.items()}
    p.update({k: declaration(s["store"], v) for k, v in STORE_METHODS.items()})
    p["HINT_FIELD"] = declaration(s["vm"], "@Published var contextUsageHint:")
    p["CACHE"] = declaration(s["provider"], "final class ProviderCredentialCache:")
    p["DESCRIPTOR"] = declaration(s["adapters"], "struct QuotaInstanceDescriptor:")
    p["FENCE"] = declaration(s["store"], "enum QuotaCredentialFence")
    p["REQUEST"] = declaration(s["store"], "static func credentialForRequest(")
    for name in ("ContextUsage", "ContextUsageHint", "TokenCountFormatter"):
        keyword = "enum" if name == "TokenCountFormatter" else "struct"
        p[name] = declaration(s["models"], keyword + " " + name + (" " if keyword == "enum" else ":"))
    # Whole pure production files, including their unchanged import Foundation.
    p["QUOTA_MODELS"] = s["quota_models"]
    p["RULES"] = s["rules"]
    for name in DISPLAY_TYPES:
        p[name] = declaration(s["display"], "enum " + name + (":" if name in
            ("QuotaTone", "QuotaLevel") else " "))
    return p


def balanced_swift_delimiters(text):
    """Structural extraction check only, not a Swift parser or compilation."""
    stack = []
    pairs = {"}": "{", ")": "(", "]": "["}
    for char in code_mask(text):
        if char in "{([":
            stack.append(char)
        elif char in pairs:
            if not stack or stack.pop() != pairs[char]:
                return False
    return not stack


def contracts(p, s):
    c = {k: code_mask(v) for k, v in p.items()}
    store = code_mask(s["store"])
    vm = code_mask(s["vm"])
    refresh = c["REFRESH"]
    nil_branch = refresh.split("guard let previous = contextUsageHint else {", 1)[-1].split(
        "guard let usage", 1)[0]
    fetch = code_mask(declaration(s["store"], "private func performFetch("))
    async_refresh = code_mask(declaration(s["store"], "func refresh(instanceId:"))
    remove = code_mask(declaration(s["store"], "private func removeInstance("))
    cache = c["CACHE"]
    sync = code_mask(declaration(s["config"], "private func registerKeychainSyncObserver("))
    raw_restore = code_mask(declaration(s["config"], "static func saveRawOAuthToken("))
    auth = code_mask(declaration(s["config"], "private static func notifyAuthChanged("))
    due = code_mask(declaration(s["store"], "func refreshIfDue("))
    observation = code_mask(declaration(s["store"], "func observeSubscriptionHeaders("))
    return {
        "complete declarations are balanced and include every shared display method":
            all(balanced_swift_delimiters(value) for value in p.values())
            and all(method in c[key] for key, method in [
                ("QuotaFormat", "static func shortText("),
                ("QuotaPickerHintRules", "static func memberPill("),
                ("QuotaComposerHintRules", "static func segment("),
                ("QuotaComposerHintRules", "static func windowsFigure("),
                ("QuotaToneRules", "static func pillTone("),
                ("QuotaLevelRules", "static func level("),
                ("TokenCountFormatter", "static func short(")]),
        "refresh only an existing hint; nil cancels local expiry":
            "guard let previous = contextUsageHint else {" in refresh
            and "return" in nil_branch and "composerQuotaExpiryTask?.cancel()" in nil_branch,
        "refresh retains announced generation and does not advance counter":
            bool(re.search(r"generation:\s*previous\.generation\s*,", refresh))
            and "contextUsageHintGeneration" not in refresh,
        "refresh clears absent usage and publishes only changed content":
            "guard let usage = contextUsage else {" in refresh
            and "contextUsageHint = nil" in refresh
            and "if next != previous { contextUsageHint = next }" in refresh,
        "one-shot expiry cancels previous task and checks cancellation":
            all(t in c["SCHEDULE"] for t in ["composerQuotaExpiryTask?.cancel()",
                "nextModelViewExpiry(", "Task.sleep(", "guard !Task.isCancelled",
                "self?.refreshComposerQuotaHint()"]),
        "production hint property reschedules on replacement/removal":
            "didSet { scheduleComposerQuotaExpiry() }" in c["HINT_FIELD"],
        "display-only entry resolution excludes credential/routing/network triggers":
            all(t not in "\n".join(c[k] for k in VM_METHODS) for t in
                ["resolveCurrentEntry(", "hasAnyCredential", "refreshIfDue(",
                 "beginWatching(", "credential(for:", "URLSession", "SecItem"])
            and "composerQuotaEntry()" in c["PART"],
        "ambiguous legacy/default group entries cannot guess an account":
            "matches.count == 1" in c["ENTRY"] and "if !matches.isEmpty { return nil }" in c["ENTRY"]
            and "!entry.isHidden" in c["ENTRY"] and "isEnabled == true" in c["ENTRY"],
        "hot modelView reads cheap credential epoch and enabled config":
            "guard credentialIsValidated(instanceId)," in c["VIEW"]
            and "isEnabled == true" in c["VIEW"]
            and "cheapCredentialStamp(for: instanceId)" in c["VALIDATED"]
            and "validatedStamps[instanceId]" in c["VALIDATED"],
        "hot validation requires the current provider descriptor":
            "validatedDescriptors[instanceId] == Self.descriptor(for: current)" in c["VALIDATED"],
        "credential fence rejects unvalidated and unequal epochs":
            bool(re.search(r"\{\s*validated == current\s*\}", c["FENCE"])),
        "pending result identity guard covers stamp mapping subject epoch enabled descriptor":
            all(t in c["CURRENT"] for t in ["cheapCredentialStamp(for: instanceId)",
                "validatedStamps[instanceId] == stamp", "instanceSubjects[instanceId] == flightKey.subjectId",
                "subjectEpochs[flightKey.subjectId, default: 0] == flightKey.epoch",
                "current.isEnabled", "Self.descriptor(for: current) == descriptor"]),
        "last detach advances subject epoch before stable OAuth subject reuse":
            "if s.instanceIds.isEmpty {" in remove and "subjectEpochs[sid, default: 0] &+= 1" in remove,
        "fetch post-await success and failure guards precede merge/failure recording":
            fetch.count("guard fetchIsCurrent(") >= 2
            and fetch.index("guard fetchIsCurrent(") < fetch.index("return recordFailure(")
            and fetch.rindex("guard fetchIsCurrent(") < fetch.index("QuotaMerge.ingest("),
        "single-flight joining caller revalidates after awaiting result":
            "let result = await singleFlight.run(flightKey)" in async_refresh
            and async_refresh.rindex("guard fetchIsCurrent(") > async_refresh.index("let result = await")
            and "return result" in async_refresh,
        "passive headers compare request-time epoch before attach and merge":
            "guard stamp == 0" not in observation
            and "cheapCredentialStamp(for: instanceId) == credentialStamp" in observation
            and observation.index("== credentialStamp") < observation.index("attach(instanceId:")
            < observation.index("QuotaMerge.ingest(")
            and "let stamp = credentialStamp" in observation,
        "matching passive headers initialize without active fetch prerequisite":
            "guard credentialIsValidated(instanceId)" not in observation
            and "discardChangedIdentity(instanceId)" in observation
            and "if !credentialIsValidated(instanceId), instanceSubjects[instanceId] != nil" in observation
            and "QuotaRefreshGate.recordObservation(" in observation,
        "request helper brackets async credential acquisition and suppresses unstable epoch":
            "var stamp = cache.cheapCredentialStamp(for: instanceId)" in c["REQUEST"]
            and c["REQUEST"].count("try await provider()") == 3
            and "cache.cheapCredentialStamp(for: instanceId) == stamp ? stamp : nil" in c["REQUEST"],
        "subscription response plumbing carries acquisition stamp instead of response-time recapture":
            all(t in code_mask(s["anthropic"]) for t in ["QuotaObservationSink.credentialForRequest(",
                "self.quotaCredentialStamp = acquired.stamp", "let credentialStamp = quotaCredentialStamp"])
            and bool(re.search(r"recordAnthropicResponse\([^)]*credentialStamp:\s*credentialStamp", code_mask(s["anthropic"])))
            and all(t in code_mask(s["openai"]) for t in ["QuotaObservationSink.credentialForRequest(",
                "quotaCredentialStamp = acquired.stamp"])
            and bool(re.search(r"recordCodexResponse\([^)]*credentialStamp:\s*quotaCredentialStamp", code_mask(s["openai"])))
            and "guard let instanceId, let credentialStamp else { return }" in store,
        "raw OAuth restore reaches the synchronous epoch and auth notification path":
            "notifyAuthChanged(instanceId: instanceId)" in raw_restore
            and "markCredentialChanged(instanceId)" in auth and "authRevision &+= 1" in auth,
        "Darwin sync revokes epochs before MainActor auth publication":
            "markAllCredentialsChanged()" in sync
            and sync.index("markAllCredentialsChanged()") < sync.index("Task { @MainActor")
            and "authRevision &+= 1" in sync,
        "global identity mutation includes epoch-zero readers without probing":
            "credentialStamps[instanceId] = stamp" in declaration(cache, "func cheapCredentialStamp(")
            and "for id in Array(credentialStamps.keys)" in declaration(cache, "func markAllCredentialsChanged(")
            and "&+= 1" in declaration(cache, "func markAllCredentialsChanged("),
        "unvalidated cache can reach local identity validation before network gate":
            "if credentialIsValidated(instanceId), let sid = instanceSubjects[instanceId]" in due
            and async_refresh.index("attach(instanceId: instanceId, to: subjectId, maskedKey: maskedKey, stamp: initialStamp)")
            < async_refresh.index("QuotaRefreshGate.decide(")
            and async_refresh.index("QuotaAccountKey.derive(from: credential)")
            < async_refresh.index("attach(instanceId:")
            and "guard decision.isAllowed else { return .blocked(decision) }" in async_refresh,
        "expiry routes through current applicable modelView and pool freshness":
            "let view = modelView(" in c["EXPIRY"] and "view.bound.compactMap" in c["EXPIRY"]
            and "freshness.freshness(ofAmountsIn: pool, now: now) != .expired" in c["NEXT"]
            and "freshness.freshness(of: window, now: now) != .expired" in c["NEXT"]
            and "deadlines.filter { $0 > now }.min()" in c["NEXT"],
        "inclusive age boundary gets positive epsilon; reset participates in deadline":
            "let epsilon: TimeInterval = 0.01" in c["NEXT"]
            and "freshness.activeAmountsStale + epsilon" in c["NEXT"]
            and "min(window.resetsAt ?? ageExpiry, ageExpiry)" in c["NEXT"],
        "credential cache reads are lock-only and ordinary invalidation keeps epochs":
            "credentialStamps[instanceId, default: 0]" in declaration(cache, "func cheapCredentialStamp(")
            and "&+= 1" in declaration(cache, "func markCredentialChanged(")
            and all("credentialStamps" not in declaration(cache, n) for n in
                    ["func invalidate(", "func invalidateAll("]),
        "quota/config/auth notifications hop past Published willSet":
            all(re.search(re.escape(t) + r"\s*\.receive\(on: DispatchQueue.main\)\s*\.sink", vm)
                for t in ["QuotaStore.shared.$revision.dropFirst()",
                    "ProviderConfigStore.shared.$config.dropFirst()",
                    "ProviderConfigStore.shared.$authRevision.dropFirst()"]),
        "foreground and model change refresh plus deinit cleanup remain wired":
            "composerQuotaForegroundObserver = NotificationCenter.default.addObserver(" in vm
            and "self.cancelWorkBoundToPreviousModel(reason:" in vm
            and "self.refreshComposerQuotaHint()" in vm
            and "composerQuotaExpiryTask?.cancel()" in vm
            and "NotificationCenter.default.removeObserver(observer)" in vm,
    }


MUTANTS = [
    ("truncated enum", "QuotaFormat", "enum QuotaFormat {", "enum QuotaFormat {{", "complete declarations"),
    ("missing display method", "QuotaComposerHintRules", "static func windowsFigure(", "static func missingFigure(", "complete declarations"),
    ("truncated formatter", "TokenCountFormatter", "enum TokenCountFormatter {", "enum TokenCountFormatter {{", "complete declarations"),
    ("generation advance", "REFRESH", "generation: previous.generation", "generation: previous.generation + 1", "refresh retains"),
    ("announce from nil", "REFRESH", "guard let previous = contextUsageHint else {", "if let previous = contextUsageHint {", "refresh only"),
    ("skip changed-only publish", "REFRESH", "if next != previous", "if true", "refresh clears"),
    ("skip task cancellation", "SCHEDULE", "guard !Task.isCancelled", "guard true", "one-shot expiry"),
    ("routing probe on refresh", "PART", "composerQuotaEntry()", "resolveCurrentEntry()", "display-only"),
    ("skip hot epoch check", "VIEW", "guard credentialIsValidated(instanceId),", "guard true,", "hot modelView"),
    ("skip hot descriptor match", "VALIDATED", "validatedDescriptors[instanceId] == Self.descriptor(for: current)", "true", "hot validation"),
    ("accept unvalidated epoch", "FENCE", "validated == current", "validated == nil || validated == current", "credential fence"),
    ("skip pending subject epoch", "CURRENT", "subjectEpochs[flightKey.subjectId, default: 0] == flightKey.epoch,", "", "pending result"),
    ("skip pending credential stamp", "CURRENT", "validatedStamps[instanceId] == stamp,", "", "pending result"),
    ("skip pending descriptor", "CURRENT", "Self.descriptor(for: current) == descriptor", "true", "pending result"),
    ("drop inclusive boundary epsilon", "NEXT", "freshness.activeAmountsStale + epsilon", "freshness.activeAmountsStale", "inclusive age"),
    ("ignore expired amount filtering", "NEXT", "freshness.freshness(ofAmountsIn: pool, now: now) != .expired", "true", "expiry routes"),
    ("relabel unstable request epoch", "REQUEST", "== stamp ? stamp : nil", "== stamp ? stamp : stamp", "request helper"),
    ("sync omits epoch-zero reader tracking", "CACHE", "credentialStamps[instanceId] = stamp", "", "global identity"),
]

SOURCE_MUTANTS = [
    ("skip passive request epoch", "store", "cheapCredentialStamp(for: instanceId) == credentialStamp,",
     "cheapCredentialStamp(for: instanceId) >= 0,", "passive headers compare"),
    ("omit raw restore epoch notification", "config", "        notifyAuthChanged(instanceId: instanceId)\n    }\n\n    static func loadRawOAuthToken",
     "    }\n\n    static func loadRawOAuthToken", "raw OAuth restore"),
    ("Darwin event only clears TTL", "config", "ProviderCredentialCache.shared.markAllCredentialsChanged()",
     "ProviderCredentialCache.shared.invalidateAll()", "Darwin sync"),
    ("gate persisted cache without local validation", "store", "if credentialIsValidated(instanceId), let sid = instanceSubjects[instanceId],",
     "if let sid = instanceSubjects[instanceId],", "unvalidated cache"),
]


def build(p, template):
    slots = {
        "PURE": "\n\n".join(p[k] for k in ["QUOTA_MODELS", "RULES", *DISPLAY_TYPES,
            "ContextUsage", "ContextUsageHint", "TokenCountFormatter", "FENCE", "CACHE", "DESCRIPTOR"]),
        "VM": "\n\n".join(p[k] for k in ["HINT_FIELD", *VM_METHODS]),
        "STORE": "\n\n".join(p[k] for k in STORE_METHODS),
        "REQUEST": p["REQUEST"],
    }
    for key, value in slots.items():
        marker = "/*@@" + key + "@@*/"
        if template.count(marker) != 1:
            raise ValueError("expected one injection marker " + marker)
        template = template.replace(marker, value)
    if "/*@@" in template:
        raise ValueError("unresolved injection marker")
    return template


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
        print(("PASS " if ok else "FAIL ") + label, flush=True)

    try:
        sources = {k: (ROOT / path).read_text() for k, path in PATHS.items()}
        p = extract(sources)
        template = FIXTURE.read_text()
        check(all(v in "\n".join(sources.values()) for v in p.values()),
              f"{len(p)} complete production fragments extracted byte-for-byte from current disk")
        checks = contracts(p, sources)
        for name, ok in checks.items():
            check(ok, name)
        for name, key, old, new, prefix in MUTANTS:
            mutated = dict(p)
            mutated[key] = p[key].replace(old, new)
            contract = next(n for n in checks if n.startswith(prefix))
            check(old in p[key] and not contracts(mutated, sources)[contract],
                  "negative static mutant rejected: " + name)
        for name, key, old, new, prefix in SOURCE_MUTANTS:
            mutated_sources = dict(sources)
            mutated_sources[key] = sources[key].replace(old, new)
            contract = next(n for n in checks if n.startswith(prefix))
            check(old in sources[key] and not contracts(p, mutated_sources)[contract],
                  "negative static source mutant rejected: " + name)
        program = build(p, template)
        check(all(program.count(v) == 1 for v in p.values()),
              "each injected declaration appears exactly once, without body/timing rewrites")
        check(balanced_swift_delimiters(program),
              "complete emitted Swift is delimiter-balanced (structural only, not compilation)")
        check(set(re.findall(r"^import (\w+)", program, re.M)) == {"Foundation"}
              and all(t not in code_mask(program) for t in ["URLSession", "SecItem", "import UIKit"]),
              "generated harness is Foundation-only without network/Keychain entry points")
        check("var nativeObservations: [String: FixtureNativeObservation] = [:]" in template
              and 'preconditionFailure("native observation needs the native-composer-credits suite")' in template
              and "nativeObservations = [:]" in template,
              "generic-only fixture refuses unverified native observations; native suite covers real tickets")
        registered = re.findall(r"await run\(\"[^\"]+\", (\w+)\)", template)
        check(len(registered) >= 20 and len(registered) == len(set(registered))
              and all("static func " + n + "() async" in template for n in registered),
              f"{len(registered)} distinct async behavioral scenarios registered (NOT executed statically)")
        check("@MainActor static func main() async" in template
              and "withCheckedContinuation" in template,
              "async MainActor harness includes deterministic suspended pending-result boundary")
        if args.emit_swift:
            args.emit_swift.write_text(program)
            check(args.emit_swift.read_bytes() == program.encode(), "emitted harness round-trips byte-for-byte")
            print("EMIT " + str(args.emit_swift), flush=True)
        for key, path in PATHS.items():
            print("SOURCE sha256 " + hashlib.sha256(sources[key].encode()).hexdigest() + " " + path)
        print("HARNESS sha256 " + hashlib.sha256(program.encode()).hexdigest())
    except (ValueError, OSError, KeyError) as error:
        check(False, "source extraction/fixture validation: " + str(error))
        program = ""
    print(f"SUMMARY static: {passed} PASS, {failed} FAIL", flush=True)
    if failed:
        print("SKIP runtime: static contract failed; Swift compile/execution NOT run")
        return 1
    if args.static_only:
        print("SKIP runtime: --static-only; Swift compile/execution NOT run")
        return 0
    swiftc = shutil.which("swiftc")
    if not swiftc:
        print(("FAIL" if args.require_swift else "SKIP") +
              " runtime: swiftc unavailable; Swift compile/execution NOT run")
        return 1 if args.require_swift else 0
    with tempfile.TemporaryDirectory(prefix="composer-quota-refresh-") as tmp:
        source, binary = Path(tmp) / "regression.swift", Path(tmp) / "regression"
        source.write_text(program)
        try:
            subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", str(source),
                            "-o", str(binary)], check=True, timeout=120)
            subprocess.run([str(binary)], check=True, timeout=60)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            print("FAIL runtime: " + str(error))
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
