#!/usr/bin/env python3
"""Offline native WB/TRAE quota regression using unchanged production Swift.

STATIC checks/mutants validate transport wiring, not transport execution. RUNTIME
cases compile only extracted Foundation declarations against explicit IO/config
fakes. --require-swift fails closed when swiftc is unavailable; --static-only
never claims compilation or runtime success. No app startup/network/credentials.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from test_prompt_rewrite_regression import code_mask, declaration

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "scripts/fixtures/NativeComposerCreditsRegression.swift"
PATHS = {
    "models": "src/ios/Providers/Quota/QuotaModels.swift",
    "rules": "src/ios/Providers/Quota/QuotaRules.swift",
    "persistence": "src/ios/Providers/Quota/QuotaPersistence.swift",
    "store": "src/ios/Providers/Quota/QuotaStore.swift",
    "adapters": "src/ios/Providers/Quota/QuotaAdapters.swift",
    "wb": "src/ios/Providers/WorkBuddy/WorkBuddyCheckInStore.swift",
    "trae": "src/ios/Providers/Trae/TraeCheckInStore.swift",
    "wb_summary": "src/ios/Providers/WorkBuddy/WorkBuddyCreditSummary.swift",
    "trae_summary": "src/ios/Providers/Trae/TraeCreditSummary.swift",
    "wb_gate": "src/ios/Providers/WorkBuddy/WorkBuddyOAuthCredentialGate.swift",
    "trae_gate": "src/ios/Providers/Trae/TraeCheckInCredentialGate.swift",
    "config_gate": "src/ios/Providers/Trae/TraeCheckInConfigurationGate.swift",
    "config": "src/ios/Providers/ProviderConfigStore.swift",
    "provider": "src/ios/Providers/ProviderInstance.swift",
    "context": "src/ios/Agent/Chat/AIChatViewModel+ContextUsage.swift",
    "wb_engine": "src/ios/Providers/WorkBuddy/WorkBuddyCheckInEngine.swift",
    "wb_region": "src/ios/Providers/WorkBuddy/WorkBuddyRegion.swift",
    "trae_engine": "src/ios/Providers/Trae/TraeCreditRefreshEngine.swift",
    "trae_checkin_engine": "src/ios/Providers/Trae/TraeCheckInEngine.swift",
    "trae_wire": "src/ios/Providers/Trae/TraeCheckInProtocol.swift",
    "detail": "src/ios/Views/Providers/QuotaDetailSheet.swift",
    "section": "src/ios/Views/Providers/ProviderQuotaSection.swift",
}


STORE_METHODS = {
    "BEGIN": "func beginNativeBalanceObservation(",
    "CURRENT": "private func nativeObservationIsCurrent(",
    "OBSERVE": "func observeNativeBalance(",
    "INVALIDATE": "func invalidateNativeBalance(",
    "VIEW": "func modelView(",
    "VALIDATED": "private func credentialIsValidated(",
    "EXPIRY": "func nextModelViewExpiry(",
    "NEXT": "static func nextExpiry(",
    "DESCRIPTOR_MAP": "static func descriptor(for instance:",
    "ATTACH": "private func attach(",
    "DETACH": "private func detach(",
    "REMOVE": "private func removeInstance(",
    "NEW_SUBJECT": "private static func newSubject(",
    "SUBJECT_ID": "func subjectId(for instanceId:",
    "SUBJECT": "func subject(_ id:",
    "NATIVE_READABLE": "private func nativeSubjectIsReadable(",
    "POOLS": "func pools(of subject:",
    "BINDINGS": "func bindings(of subject:",
    "SHARING": "func sharingInstanceIds(",
    "KIND_ORDER": "private static func kindOrder(",
}


def extract(s):
    p = {"MODELS": s["models"], "RULES": s["rules"]}
    for key, source, needle in [
        ("WB_SUMMARY", "wb_summary", "struct WorkBuddyCreditSummary:"),
        ("TRAE_SUMMARY", "trae_summary", "struct TraeCreditSummary:"),
        ("WB_GATE", "wb_gate", "final class WorkBuddyOAuthCredentialGate:"),
        ("TRAE_GATE", "trae_gate", "final class TraeCheckInCredentialGate:"),
        ("CONFIG_GATE", "config_gate", "final class TraeCheckInConfigurationGate"),
        ("DESCRIPTOR", "adapters", "struct QuotaInstanceDescriptor:"),
        ("DETECTOR", "adapters", "enum QuotaVendorDetector"),
        ("CONSOLE_LINK", "adapters", "enum QuotaConsoleLink"),
        ("STORE_FILE", "persistence", "struct QuotaStoreFile:"),
        ("CACHE", "provider", "final class ProviderCredentialCache:"),
        ("FENCE", "store", "enum QuotaCredentialFence"),
        ("NATIVE_CONFIG", "store", "enum NativeBalanceConfigurationGate"),
        ("NATIVE_FENCE", "store", "enum NativeBalanceCredentialFence"),
        ("TICKET", "store", "struct NativeBalanceObservation"),
        ("NATIVE_ADAPTER", "adapters", "struct NativeBalanceQuotaAdapter:"),
        ("FETCH_ERROR", "adapters", "struct QuotaFetchError:"),
        ("PROVIDER_CONFIG", "provider", "var traeCheckInConfiguration:"),
        ("WB_ENGINE", "wb_engine", "final class WorkBuddyCheckInEngine"),
        ("WB_REGION", "wb_region", "enum WorkBuddyRegion:"),
        ("TRAE_ENGINE", "trae_engine", "final class TraeCreditRefreshEngine"),
        ("TRAE_ACCOUNT", "trae_checkin_engine", "struct Account:"),
        ("WIRE_REPLY", "trae_wire", "struct Reply:"),
        ("WIRE_FAILURE", "trae_wire", "enum Failure:"),
        ("WIRE_CLASSIFY", "trae_wire", "static func failure("),
    ]:
        p[key] = declaration(s[source], needle)
    p.update({key: declaration(s["store"], needle) for key, needle in STORE_METHODS.items()})
    for name in ("QuotaFormat", "QuotaPickerHintRules", "QuotaComposerHintRules", "QuotaTone",
                 "QuotaToneRules", "QuotaLevel", "QuotaLevelRules"):
        p[name] = declaration(s["persistence"], "enum " + name + (":" if name in ("QuotaTone", "QuotaLevel") else " "))
    return p


def build(p, template):
    for key, value in p.items():
        marker = "/*@@" + key + "@@*/"
        if template.count(marker) != 1:
            raise ValueError("expected one injection slot " + key)
        template = template.replace(marker, value)
    if "/*@@" in template:
        raise ValueError("unresolved fixture slot")
    return template


def before(text, first, second):
    a, b = text.find(first), text.find(second)
    return 0 <= a < b


def ordered(text, *tokens):
    offset = 0
    for token in tokens:
        found = text.find(token, offset)
        if found < 0:
            return False
        offset = found + len(token)
    return True


def balanced_swift_delimiters(text):
    """Structural extraction guard only; this is NOT a Swift parser/typecheck."""
    stack = []
    pairs = {"}": "{", ")": "(", "]": "["}
    for char in code_mask(text):
        if char in "{([":
            stack.append(char)
        elif char in pairs:
            if not stack or stack.pop() != pairs[char]:
                return False
    return not stack


def console_covers_vendors(models, console):
    vendor = code_mask(declaration(models, "enum QuotaVendor:"))
    names = {name.strip() for group in re.findall(r"^\s*case\s+([^\n]+)", vendor, re.M)
             for name in group.split(",")}
    cases = re.findall(r"\bcase\s+([^:]+):", code_mask(console))
    covered = set(re.findall(r"\.([A-Za-z]\w*)", "\n".join(cases)))
    return bool(names) and names <= covered


def contracts(p, s):
    c = {k: code_mask(v) for k, v in p.items()}
    make = code_mask(declaration(s["models"], "static func make(vendor:"))
    return {
        "extracted declarations are delimiter-balanced and contain complete shared display rules":
            all(balanced_swift_delimiters(value) for value in p.values())
            and all(method in c[key] for key, method in [
                ("QuotaFormat", "static func shortText("),
                ("QuotaPickerHintRules", "static func memberPill("),
                ("QuotaComposerHintRules", "static func segment("),
                ("QuotaComposerHintRules", "static func windowsFigure("),
                ("QuotaToneRules", "static func pillTone("),
                ("QuotaLevelRules", "static func level(")]),
        "official console switch explicitly covers every current QuotaVendor":
            console_covers_vendors(p["MODELS"], p["CONSOLE_LINK"]),
        "conversion rejects WB -1 and nonfinite; only TRAE supports unlimited":
            "remaining.isFinite" in make and "vendor == .trae" in make
            and "remaining == -1" in make and "remaining >= 0" in make,
        "conversion uses only remaining, account-wide instance identity":
            "QuotaAmounts(total: nil, used: nil, remaining: value)" in make
            and 'accountKey: "instance:\\(instanceId)"' in p["MODELS"]
            and "target: .subject" in make and "amounts = nil" in make,
        "begin clears previous success before capturing request ticket":
            before(c["BEGIN"], "invalidateNativeBalance(", "let ticket =")
            and "cheapCredentialStamp(for: instanceId)" in c["BEGIN"]
            and "nativeObservations[instanceId] = ticket" in c["BEGIN"],
        "begin enforces native eligibility default OAuth enabled config":
            "instance.isEnabled" in c["BEGIN"] and "instance.credentialType == .oauth" in c["BEGIN"]
            and "if d.isOAuth, d.customBaseURL == nil" in c["DETECTOR"] and "fence.isCurrent(instanceId:" in c["BEGIN"]
            and "QuotaVendorDetector.vendor(for: descriptor) == fence.vendor" in c["BEGIN"],
        "ticket current checks request id, generic epoch, descriptor, config epoch, native fence":
            all(token in c["CURRENT"] for token in ["nativeObservations[id]?.id == ticket.id",
                "NativeBalanceConfigurationGate.generation(id) == ticket.configuration",
                "cheapCredentialStamp(for: id) == ticket.credentialStamp", "current.isEnabled",
                "Self.descriptor(for: current) == ticket.descriptor", "ticket.nativeFence.isCurrent(instanceId: id)"]),
        "ingest validates captured request before merge, unknown clears observation":
            before(c["OBSERVE"], "guard nativeObservationIsCurrent(ticket)", "QuotaMerge.ingest(")
            and "invalidateNativeBalance(instanceId: id)" in c["OBSERVE"]
            and "changed(persist: false)" in c["OBSERVE"],
        "read keeps generic epoch and additionally checks native request fence":
            "nativeObservationIsCurrent(ticket)" in c["VALIDATED"]
            and "isTransientNativeBalance == true" in c["VALIDATED"]
            and "QuotaCredentialFence.accepts(validated: validatedStamps[instanceId]" in c["VALIDATED"]
            and "guard credentialIsValidated(instanceId)," in c["VIEW"],
        "config gate stores tombstones for deletion/ABA and full descriptor changes":
            "Set(before.keys).union(after.keys)" in c["NATIVE_CONFIG"]
            and "guard before[id] != after[id]" in c["NATIVE_CONFIG"]
            and "generations[id] = UUID()" in c["NATIVE_CONFIG"]
            and "removeValue" not in c["NATIVE_CONFIG"],
        "native credential fence requires matching instance and real gate":
            c["NATIVE_FENCE"].count("stamp.instanceId == instanceId") == 2
            and "WorkBuddyOAuthCredentialGate.shared.isCurrent(stamp)" in c["NATIVE_FENCE"]
            and "TraeCheckInCredentialGate.shared.isCurrent(stamp)" in c["NATIVE_FENCE"]
            and "TraeCheckInConfigurationGate.shared.generation(" in c["NATIVE_FENCE"],
        "hot reads and identity predicates have no credential IO or network entrypoint":
            not any(token in "\n".join(c[k] for k in ["VIEW", "VALIDATED", "CURRENT", "EXPIRY", "NATIVE_FENCE"])
                for token in ["SecItem", "ProviderKeychainHelper", "URLSession", "validAccessToken(",
                              ".resolve(", ".start(", ".refresh(", ".load(", "beginWatching("]),
        "native adapter cannot schedule/manual fetch and fetch fails closed":
            "active: false" in c["NATIVE_ADAPTER"] and "manualRefresh: false" in c["NATIVE_ADAPTER"]
            and "throw QuotaFetchError(" in c["NATIVE_ADAPTER"]
            and not any(t in c["NATIVE_ADAPTER"] for t in ["URLSession", ".request(", "await "]),
        "expiry uses applicable real modelView and inclusive six-hour epsilon":
            "let view = modelView(" in c["EXPIRY"] and "view.bound.compactMap" in c["EXPIRY"]
            and "freshness.activeAmountsStale + epsilon" in c["NEXT"]
            and "let epsilon: TimeInterval = 0.01" in c["NEXT"]
            and "deadlines.filter { $0 > now }.min()" in c["NEXT"],
        "WB parser rejects boolean and nonfinite input":
            "CFGetTypeID(number) != CFBooleanGetTypeID()" in c["WB_SUMMARY"]
            and "$0.isFinite && $0 >= 0" in c["WB_SUMMARY"],
        "persistence filters native at encode and decode independently":
            "enc.encode(file.excludingNativeBalances)" in c["STORE_FILE"]
            and "return file.excludingNativeBalances" in c["STORE_FILE"]
            and all(t in c["STORE_FILE"] for t in ["file.subjects.removeAll", "file.pools.removeAll",
                "file.bindings.removeAll", "file.mappings.removeAll", "file.summaries.removeAll",
                "file.instanceSubjects = file.instanceSubjects.filter"])
            and "capabilities" not in c["OBSERVE"],
        "fallback boundary propagates through conversion, merge, expiry and freshness":
            "validBefore: validBefore" in c["OBSERVE"]
            and "pool.validBefore.map { min($0, ageExpiry) } ?? ageExpiry" in c["NEXT"]
            and "now >= validBefore" in c["RULES"]
            and "existing.validBefore = incoming.validBefore" in c["RULES"]
            and "balanceValidBefore" in c["TRAE_SUMMARY"]
            and "fallbackValidBefore.map { min($0, date) } ?? date" in c["TRAE_SUMMARY"],
        "native side reads require same fenced subject":
            all(t in c["NATIVE_READABLE"] for t in ["isTransientNativeBalance", "credentialIsValidated"])
            and "!credentialIsValidated(instanceId)" in c["SUBJECT_ID"]
            and all("nativeSubjectIsReadable(" in c[k] for k in ["SUBJECT", "POOLS", "BINDINGS"])
            and "subjectId(for: instanceId)" in c["SHARING"],
        "TRAE parser direct source priority and complete fallback remain distinct":
            "reportedTraeBalance ?? Self.sum(endpoints.values.map" in c["TRAE_SUMMARY"]
            and "values.allSatisfy({ $0 != nil })" in c["TRAE_SUMMARY"]
            and "return directAmount(row[" in c["TRAE_SUMMARY"]
            and 'integer(row["source"]) == 1' in p["TRAE_SUMMARY"],
    }


# Mutants only change in-memory extracted text. Each targeted contract must
# turn false; a source/extraction failure is not counted as mutant detection.
MUTANTS = [
    ("QuotaFormat", "static func shortText(", "static func incompleteShortText(", "extracted declarations"),
    ("QuotaFormat", "enum QuotaFormat {", "enum QuotaFormat {{", "extracted declarations"),
    ("CONSOLE_LINK", ".workBuddy, .trae,", "", "official console switch"),
    ("DETECTOR", "if d.isOAuth, d.customBaseURL == nil", "if true", "begin enforces"),
    ("STORE_FILE", "enc.encode(file.excludingNativeBalances)", "enc.encode(file)", "persistence filters"),
    ("STORE_FILE", "return file.excludingNativeBalances", "return file", "persistence filters"),
    ("STORE_FILE", "file.bindings.removeAll { nativeKey($0.poolKey) }", "", "persistence filters"),
    ("NEXT", "pool.validBefore.map { min($0, ageExpiry) } ?? ageExpiry", "ageExpiry", "fallback boundary"),
    ("RULES", "now >= validBefore", "false", "fallback boundary"),
    ("POOLS", "guard nativeSubjectIsReadable(subject) else { return [] }", "", "native side reads"),
    ("CURRENT", "nativeObservations[id]?.id == ticket.id,", "true,", "ticket current"),
    ("CURRENT", "NativeBalanceConfigurationGate.generation(id) == ticket.configuration,", "", "ticket current"),
    ("CURRENT", "cheapCredentialStamp(for: id) == ticket.credentialStamp", "cheapCredentialStamp(for: id) == 0", "ticket current"),
    ("CURRENT", "Self.descriptor(for: current) == ticket.descriptor", "true", "ticket current"),
    ("CURRENT", "ticket.nativeFence.isCurrent(instanceId: id)", "true", "ticket current"),
    ("BEGIN", "invalidateNativeBalance(instanceId: instanceId)", "/* dropped invalidation */", "begin clears"),
    ("OBSERVE", "guard nativeObservationIsCurrent(ticket)", "guard true", "ingest validates"),
    ("OBSERVE", "changed(persist: false)", "changed()", "ingest validates"),
    ("VALIDATED", "nativeObservationIsCurrent(ticket)", "true", "read keeps"),
    ("NATIVE_CONFIG", "generations[id] = UUID()", "generations[id] = generation(id)", "config gate"),
    ("NATIVE_FENCE", "stamp.instanceId == instanceId", "true", "native credential fence"),
    ("NATIVE_ADAPTER", "active: false", "active: true", "native adapter"),
    ("NATIVE_ADAPTER", "manualRefresh: false", "manualRefresh: true", "native adapter"),
    ("NEXT", "freshness.activeAmountsStale + epsilon", "freshness.activeAmountsStale", "expiry uses"),
    ("WB_SUMMARY", "CFGetTypeID(number) != CFBooleanGetTypeID()", "true", "WB parser"),
    ("TRAE_SUMMARY", "reportedTraeBalance ?? Self.sum", "reportedCombinedBalance ?? Self.sum", "TRAE parser"),
]


def wiring(s):
    """Extracted for STATIC checks only, never injected or called in Swift."""
    s = dict(s, detail_view=declaration(s["detail"], "struct QuotaDetailSheet:"))
    needles = {
        "WB_CURRENT": ("wb", "private func currentAccount("),
        "WB_REQUEST": ("wb", "private func request(_ acc:"),
        "WB_CALLBACK": ("wb", "private(set) lazy var engine:"),
        "WB_PERFORM": ("wb_engine", "private func perform("),
        "WB_VALID": ("wb_engine", "private func valid("),
        "WB_RUN": ("wb", "func run(_ id:"),
        "WB_AUTOMATIC": ("wb", "private func runAutomaticIfEnabled("),
        "TRAE_CALLBACK": ("trae", "func start()"),
        "TRAE_REFRESH": ("trae_engine", "func refresh(_ id:"),
        "TRAE_VALIDATE": ("trae_engine", "private func validate("),
        "CAN_REFRESH": ("detail", "private var canRefreshQuota:"),
        "DETAIL_BODY": ("detail_view", "var body: some View"),
        "DETAIL_REFRESH": ("detail", "private func refresh()"),
        "REFRESH_MODIFIER": ("detail", "private struct QuotaActiveRefreshModifier:"),
        "TRAE_REQUEST": ("trae", "private func request(_ account:"),
        "TRAE_CLEAR": ("trae", "func clear(_ id:"),
        "TRAE_SUSPEND": ("trae", "func suspend()"),
        "TRAE_AUTH": ("trae", "func credentialsReplaced("),
        "TRAE_CURRENT": ("trae", "private func currentAccount("),
        "TRAE_RUN": ("trae", "func run(_ id:"),
        "WB_PUBLISH": ("wb", "private func publish()"),
        "WB_START": ("wb", "func start()"),
        "DISPLAY": ("store", "func display(for instance:"),
        "DUE": ("store", "func refreshIfDue("),
        "REFRESH": ("store", "func refresh(instanceId:"),
        "TICK": ("store", "private func refreshDue("),
        "CONFIG": ("config", "@Published private(set) var config:"),
        "HINT": ("context", "func refreshComposerQuotaHint("),
        "SCHEDULE": ("context", "func scheduleComposerQuotaExpiry("),
    }
    return {key: declaration(s[source], needle) for key, (source, needle) in needles.items()}


def wiring_contracts(w):
    c = {k: code_mask(v) for k, v in w.items()}
    wb, trae = c["WB_REQUEST"], c["TRAE_REQUEST"]
    return {
        "WB STATIC transport hooks resource-summary only and only remainingCredits":
            'if path == "/billing/meter/get-user-resource-summary"' in w["WB_REQUEST"]
            and "else { balanceObservation = nil }" in wb
            and "pendingBalanceObservations[acc.id] = balanceObservation.map { (acc, $0) }" in wb
            and wb.count("beginNativeBalanceObservation(") == 1
            and "observeNativeBalance(" not in wb
            and "balanceObserved?(acc, credits.remainingCredits)" in c["WB_PERFORM"]
            and "guard Self.code(json) == 0" in c["WB_PERFORM"]
            and "pending.0 == account" in c["WB_CALLBACK"]
            and "observeNativeBalance(pending.1, remaining: remaining)" in c["WB_CALLBACK"],
        "WB STATIC account wrapper preserves cache identity and captures config ABA epoch without IO":
            ordered(c["WB_CURRENT"], "guard var account = accounts.account(id)",
                "account.configurationVersion = NativeBalanceConfigurationGate.generation(id)", "return account")
            and "self?.currentAccount($0)" in c["WB_CALLBACK"]
            and not any(t in c["WB_CURRENT"] for t in ["await ", "ProviderKeychainHelper", "Task {"]),
        "WB STATIC request identity captured after token before network and revalidated after await":
            ordered(wb, "currentAccount(acc.id) == acc", "validAccessToken(",
                "let balanceCredentialStamp =", "await accounts.resolve(acc.id, force: true)",
                "currentAccount(acc.id) == acc", "beginNativeBalanceObservation(",
                "pendingBalanceObservations[acc.id] =", "try await session.data(for: request)",
                "await accounts.resolve(acc.id, force: true)", "currentAccount(acc.id) == acc", "return reply")
            and "== balanceCredentialStamp" in wb and "stamp.generation == acc.credentialVersion" in wb,
        "TRAE STATIC credits-only transport carries pure TRAE balance and pack expiry":
            "case .checkIn: balanceObservation = nil" in trae
            and "case .credits:" in trae and "switch summary.traeRemainingBalance" in c["TRAE_CALLBACK"]
            and "case .unlimited: remaining = -1" in c["TRAE_CALLBACK"]
            and "validBefore: summary.balanceValidBefore" in c["TRAE_CALLBACK"]
            and "pending.0 == account" in c["TRAE_CALLBACK"]
            and "observeNativeBalance(pending.1, remaining: remaining" in c["TRAE_CALLBACK"]
            and "observeNativeBalance(" not in trae
            and "reportedCombinedBalance" not in c["TRAE_CALLBACK"] and ".creditsAmount" not in c["TRAE_CALLBACK"],
        "TRAE STATIC request captures identity before suspension and accepts only freshly revalidated reply":
            before(trae, "let balanceCredentialStamp =", "await Self.load(account.id)")
            and "== balanceCredentialStamp" in trae
            and before(trae, "beginNativeBalanceObservation(", "self.session.data(for: request)")
            and "fence: .trae(snapshot.stamp, configuration: account.configuration)" in trae
            and ordered(trae, "let fresh = await Self.load(account.id)",
                "fresh.identity == account.identity, fresh.stamp == snapshot.stamp", "return reply")
            and "fresh.identity == account.identity, fresh.stamp == snapshot.stamp" in trae
            and "Gate.shared.isCurrent(fresh.stamp)" in trae
            and "currentAccount(account.id) == account, fresh.eligible" in trae,
        "accepted STATIC engines validate post-await and post-parse before balance callback":
            ordered(c["WB_PERFORM"], "let summary = try await transport(",
                "guard valid(acc, intent, generation)", "let credits = WorkBuddyCreditSummary.parse(data)",
                "guard valid(acc, intent, generation)", "balanceObserved?(acc, credits.remainingCredits)")
            and all(t in c["WB_VALID"] for t in ["!Task.isCancelled", "flights[acc.id]?.generation == generation", "account(acc.id) == acc"])
            and ordered(c["TRAE_REFRESH"], "let reply = try await self.transport(acc)",
                "try self.validate(acc, flightID)", "let summary = try TraeCreditSummary.parse(",
                "try self.validate(acc, flightID)", "self.balanceObserved?(acc, summary)")
            and all(t in c["TRAE_VALIDATE"] for t in ["Task.checkCancellation()", "flights[acc.id]?.id == flightID", "account(acc.id) == acc"]),
        "WB STATIC only new accepted flight revokes balance; resumed waiters cannot erase newer success":
            ordered(c["WB_PERFORM"], "guard valid(acc, intent, generation)",
                "balanceRefreshStarted?(acc)", "records[id]?.error = nil")
            and ordered(c["WB_CALLBACK"], "engine.balanceRefreshStarted =",
                "self.currentAccount(account.id) == account",
                "self.pendingBalanceObservations[account.id] = nil",
                "invalidateNativeBalance(instanceId: account.id)")
            and all("invalidateNativeBalance(" not in c[k] for k in ["WB_RUN", "WB_AUTOMATIC"]),
        "native hidden UI STATIC balance gives provider details advice, not API key diagnosis":
            ordered(w["DETAIL_BODY"], "case .hidden:",
                "QuotaVendorDetector.vendor(for: QuotaStore.descriptor(for: instance)).isTransientNativeBalance",
                'Text("No recent balance is available. Refresh remaining credits in the provider details.")',
                "} else {", 'Text("Add an API key to see the balance.")'),
        "passive UI STATIC refresh button, pull-to-refresh and action are gated; active branch retained":
            "return !QuotaVendorDetector.vendor(for: QuotaStore.descriptor(for: instance)).isTransientNativeBalance" in c["CAN_REFRESH"]
            and "if canRefreshQuota {" in c["DETAIL_BODY"]
            and "QuotaActiveRefreshModifier(enabled: canRefreshQuota)" in c["DETAIL_BODY"]
            and "guard canRefreshQuota else { return }" in c["DETAIL_REFRESH"]
            and "if enabled {" in c["REFRESH_MODIFIER"]
            and "content.refreshable { await action() }" in c["REFRESH_MODIFIER"]
            and bool(re.search(r"else\s*\{\s*content\s*\}", c["REFRESH_MODIFIER"])),
        "TRAE STATIC detail clear/suspend retain quota but auth revokes; check-in lease stays visible-only":
            all("invalidateNativeBalance" not in c[k] for k in ["TRAE_CLEAR", "TRAE_SUSPEND"])
            and all(t in c["TRAE_CLEAR"] for t in ["visible[id] = nil", "resolutions[id] = nil", "creditEngine.reset(id)"])
            and "invalidateNativeBalance(instanceId: instanceId)" in c["TRAE_AUTH"]
            and "guard visible[id] != nil" in c["TRAE_CURRENT"]
            and "configuration(id) == item.configuration" in c["TRAE_CURRENT"],
        "TRAE STATIC new credit refresh revokes prior success before awaiting engine":
            before(c["TRAE_RUN"], "invalidateNativeBalance(instanceId: id)", "await creditEngine.refresh(id)"),
        "WB STATIC persisted/start publications do not relabel records as native observation":
            not any(t in c["WB_PUBLISH"] + c["WB_START"] for t in
                    ["beginNativeBalanceObservation", "observeNativeBalance", "NativeRemainingQuotaSnapshot"]),
        "native STATIC display bypasses inactive capability only behind live identity fence":
            "isTransientNativeBalance" in c["DISPLAY"]
            and "credentialIsValidated(instance.id)" in c["DISPLAY"]
            and before(c["DISPLAY"], "credentialIsValidated(instance.id)", "guard cap.active"),
        "generic STATIC scheduler and forced refresh stop passive adapters before credential work":
            all("capability(for: d).active" in c[k] for k in ["DUE", "REFRESH", "TICK"])
            and before(c["REFRESH"], "guard adapter.capability(for: d).active", "let credentialSource:")
            and not any(t in c["DUE"] + c["REFRESH"] + c["TICK"] for t in
                        ["WorkBuddyCheckInStore", "TraeCheckInStore", "enterForeground("]),
        "config STATIC didSet synchronously rotates native ABA gate":
            "didSet {" in c["CONFIG"] and "NativeBalanceConfigurationGate.apply(previous: oldValue.instances, current: config.instances)" in c["CONFIG"]
            and before(c["CONFIG"], "NativeBalanceConfigurationGate.apply(", "TraeCheckInConfigurationGate.shared.apply("),
        "composer STATIC existing generation retained and one-shot expiry wired without native IO":
            bool(re.search(r"generation:\s*previous\.generation\s*,", c["HINT"])) and "contextUsageHintGeneration" not in c["HINT"]
            and "if next != previous { contextUsageHint = next }" in c["HINT"]
            and all(t in c["SCHEDULE"] for t in ["nextModelViewExpiry(", "composerQuotaExpiryTask?.cancel()", "guard !Task.isCancelled"])
            and not any(t in c["HINT"] + c["SCHEDULE"] for t in ["WorkBuddyCheckInStore", "TraeCheckInStore", "validAccessToken(", "refreshIfDue("]),
    }


WIRING_MUTANTS = [
    ("WB_CURRENT", "account.configurationVersion = NativeBalanceConfigurationGate.generation(id)", "account.configurationVersion = nil", "WB STATIC account wrapper"),
    ("WB_CURRENT", "guard var account = accounts.account(id)", "guard var account = optionalUnrelatedSnapshot(id)", "WB STATIC account wrapper"),
    ("WB_REQUEST", 'if path == "/billing/meter/get-user-resource-summary"', 'if path == "/billing/checkin"', "WB STATIC transport"),
    ("WB_PERFORM", "balanceObserved?(acc, credits.remainingCredits)", "balanceObserved?(acc, records[id]?.credit)", "WB STATIC transport"),
    ("WB_CALLBACK", "pending.0 == account", "true", "WB STATIC transport"),
    ("WB_PERFORM", "balanceRefreshStarted?(acc)", "", "WB STATIC only new accepted"),
    ("WB_RUN", "await engine.run(id, intent: intent)", "await engine.run(id, intent: intent); QuotaStore.shared.invalidateNativeBalance(instanceId: id)", "WB STATIC only new accepted"),
    ("WB_AUTOMATIC", "await engine.run(id, intent: .automatic)", "await engine.run(id, intent: .automatic); QuotaStore.shared.invalidateNativeBalance(instanceId: id)", "WB STATIC only new accepted"),
    ("DETAIL_BODY", 'Text("No recent balance is available. Refresh remaining credits in the provider details.")', 'Text("Add an API key to see the balance.")', "native hidden UI STATIC"),
    ("WB_PERFORM", "guard valid(acc, intent, generation) else { return }\n            records[id]?.credits", "records[id]?.credits", "accepted STATIC engines"),
    ("TRAE_REFRESH", "try self.validate(acc, flightID)\n                self.records[id]", "self.records[id]", "accepted STATIC engines"),
    ("CAN_REFRESH", "return !QuotaVendorDetector", "return QuotaVendorDetector", "passive UI STATIC"),
    ("DETAIL_REFRESH", "guard canRefreshQuota else { return }", "", "passive UI STATIC"),
    ("REFRESH_MODIFIER", "if enabled {", "if true {", "passive UI STATIC"),
    ("WB_REQUEST", "== balanceCredentialStamp", "== 0", "WB STATIC request"),
    ("WB_REQUEST", "stamp.generation == acc.credentialVersion", "true", "WB STATIC request"),
    ("TRAE_CALLBACK", "summary.traeRemainingBalance", "summary.reportedCombinedBalance", "TRAE STATIC credits-only"),
    ("TRAE_CALLBACK", "validBefore: summary.balanceValidBefore", "validBefore: nil", "TRAE STATIC credits-only"),
    ("TRAE_CALLBACK", "pending.0 == account", "true", "TRAE STATIC credits-only"),
    ("TRAE_REQUEST", "== balanceCredentialStamp", "== 0", "TRAE STATIC request captures"),
    ("TRAE_REQUEST", "fresh.stamp == snapshot.stamp", "true", "TRAE STATIC request captures"),
    ("TRAE_CLEAR", "visible[id] = nil", "visible[id] = nil; QuotaStore.shared.invalidateNativeBalance(instanceId: id)", "TRAE STATIC detail"),
    ("TRAE_AUTH", "QuotaStore.shared.invalidateNativeBalance(instanceId: instanceId)", "", "TRAE STATIC detail"),
    ("DISPLAY", "credentialIsValidated(instance.id)", "true", "native STATIC display"),
    ("REFRESH", "guard adapter.capability(for: d).active", "guard true", "generic STATIC scheduler"),
    ("CONFIG", "NativeBalanceConfigurationGate.apply(previous: oldValue.instances, current: config.instances)", "", "config STATIC didSet"),
    ("HINT", "generation: previous.generation", "generation: previous.generation + 1", "composer STATIC existing"),
]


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
        s = {k: (ROOT / v).read_text() for k, v in PATHS.items()}
        p = extract(s)
        fixture = FIXTURE.read_text()
        check(all(value in "\n".join(s.values()) for value in p.values()),
              f"all {len(p)} production fragments extracted byte-for-byte")
        checks = contracts(p, s)
        for label, ok in checks.items():
            check(ok, "STATIC " + label)
        for key, old, new, prefix in MUTANTS:
            changed = dict(p)
            changed[key] = p[key].replace(old, new)
            label = next(label for label in checks if label.startswith(prefix))
            check(checks[label] and old in p[key] and not contracts(changed, s)[label],
                  "STATIC negative mutant: " + key + " / " + prefix + " / " + old)
        w = wiring(s)
        check(all(value in "\n".join(s.values()) for value in w.values()),
              f"all {len(w)} STATIC-only wiring declarations extracted byte-for-byte")
        for label, ok in wiring_contracts(w).items():
            check(ok, label)
        for key, old, new, prefix in WIRING_MUTANTS:
            changed = dict(w)
            changed[key] = w[key].replace(old, new)
            label = next(label for label in wiring_contracts(w) if label.startswith(prefix))
            check(wiring_contracts(w)[label] and old in w[key] and not wiring_contracts(changed)[label],
                  "STATIC wiring mutant: " + key + " / " + prefix + " / " + old)
        program = build(p, fixture)
        check(all(program.count(value) == 1 for value in p.values()),
              "all injected production fragments appear exactly once, no body rewrites")
        check(balanced_swift_delimiters(program),
              "emitted Swift delimiters balanced (structural only; NOT compilation)")
        check(not any(t in code_mask(program) for t in ["import UIKit", "import SwiftUI", "URLSession", "SecItem", "ProviderKeychainHelper"]),
              "Foundation-only harness cannot access app networking or Keychain")
        names = re.findall(r'await run\("[^\n]*", (\w+)\)', fixture)
        check(len(names) >= 29 and len(set(names)) == len(names)
              and all("static func " + name + "() async" in code_mask(fixture) for name in names),
              f"{len(names)} distinct runtime scenario bodies registered (NOT executed statically)")
        expired_cases = [code_mask(declaration(fixture, "static func " + name + "("))
                         for name in ("sixHourFreshnessAndExpiry", "explicitBoundarySchedulesAndHides")]
        check(all(all(token in case for token in ["expired.bound.count == 1",
                  "expired.effective == .unknown", "$0.status.freshness == .expired",
                  "QuotaPickerHintRules.memberPill(expired, pools: store.pools) == nil",
                  "QuotaComposerHintRules.segment(expired, pools: store.pools, now:"])
                  and ".bound.isEmpty" not in case for case in expired_cases),
              "STATIC expiry fixtures hide actual picker/composer while retaining diagnostic bindings")
        pending = code_mask(declaration(fixture, "final class PendingObservation"))
        check(all(token in pending for token in ["private var finished = false",
                  "guard !finished else", "finished = true", "Task.sleep(nanoseconds:",
                  "signalEntry(false)", "timeout.cancel()"])
              and "if pending.suspended { break }" not in code_mask(fixture),
              "STATIC asynchronous fake latches completion and uses bounded startup handshake")
        if args.emit_swift:
            args.emit_swift.write_text(program)
            print("EMIT " + str(args.emit_swift), flush=True)
    except (ValueError, OSError, KeyError) as error:
        check(False, "extraction/fixture contract: " + str(error))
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
    with tempfile.TemporaryDirectory(prefix="native-composer-credits-") as tmp:
        swift, binary = Path(tmp) / "NativeComposerCreditsRegression.swift", Path(tmp) / "regression"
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
