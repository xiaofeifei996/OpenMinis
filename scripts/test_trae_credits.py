#!/usr/bin/env python3
"""Offline contracts and production Swift credit fixtures; never vendor requests.

No Python replica of the parser. Without swiftc only static/fixture-shape checks
run; --require-swift must fail instead of representing runtime tests as passing.
"""
from pathlib import Path
import argparse
import json
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TRAE = ROOT / "src/ios/Providers/Trae"
FIXTURES = ROOT / "scripts/trae-credit-tests"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--require-swift", action="store_true")
args = parser.parse_args()
summary = (TRAE / "TraeCreditSummary.swift").read_text()
engine = (TRAE / "TraeCreditRefreshEngine.swift").read_text()
store = (TRAE / "TraeCheckInStore.swift").read_text()
ui = (TRAE / "TraeCheckInSection.swift").read_text()
fixture = (FIXTURES / "main.swift").read_text()
project = (ROOT / "src/ios/Minis.xcodeproj/project.pbxproj").read_text()
workflow = (ROOT / ".github/workflows/workbuddy-oauth-check.yml").read_text()
doc = (ROOT / "docs/trae-credits-20261205.md").read_text()
checks = 0


def check(condition, label):
    global checks
    if not condition:
        raise AssertionError(label)
    checks += 1
    print("PASS static credits:", label, flush=True)


check("user_current_entitlement_list" in summary and "require_usage" in summary
      and "full_data" in summary, "independent read-only entitlement query, not claim balance")
check('https://api.trae.cn/trae/api/v2/pay/user_current_entitlement_list' in summary,
      "fixed CN host, no user-provided entitlement URL")
check("TraeCheckInProtocol.request(.status, credential: credential)" in summary,
      "existing strict credential/header eligibility reused without sending a status request")
check('quota?["credits_limit"]' in summary and 'usage?["credits_amount"]' in summary,
      "only official quota/usage credit fields aggregated")
check("planProducts: Set<Int> = [0, 1, 4, 6, 8, 100]" in summary
      and "extraProducts: Set<Int> = [2, 3, 5, 7, 9]" in summary,
      "all official numeric product types registered")
check('pack["group_type"] != nil' in summary and "case 0: category = .plan" in summary
      and "case 1, 2, 3, 4, 5: category = .extra" in summary,
      "known groups precede legacy product fallback; unknown group remains unknown")
check("case general = 0, work = 1" in summary and "Set(packs.map(\\.endpoint))" in summary,
      "General and Work have separate aggregates")
check('base["available_endpoint"] == nil { endpoint = .general }' in summary
      and "Endpoint(rawValue: raw)" in summary, "absent endpoint default distinguished from unknown enum")
check('boolean(pack["is_hide"]) == true { continue }' in summary,
      "explicit hidden packs excluded")
check('timestamp(base["start_time"])' in summary and 'timestamp(base["end_time"])' in summary
      and 'timestamp(pack["expire_time"])' in summary,
      "expired and future packs defensively excluded using explicit timestamps")
check("n < 1e11" in summary and "n >= 1e14" in summary and "floor(n / 1_000) / 1_000" in summary,
      "seconds/milliseconds/microseconds normalization matches official thresholds")
check("isActiveStatus:" not in summary and 'integer(pack["status"])' not in summary,
      "unrelated status enums never guessed")
check('if product == 2' in summary and 'extra?["package_extra"]' in summary
      and 'extra?["subscription_extra"]' in summary and '?? base["quota"]' in summary,
      "Package quota has no base fallback; subscription does")
check("max(limit - used, 0)" in summary and "limit == -1" in summary,
      "per-pack remaining clamped; unlimited separate from used")
check("!metrics.isEmpty" in summary and "values.allSatisfy({ $0 != nil })" in summary
      and "unknownScope || items.contains" in summary, "partial/missing/unknown values cannot become misleading zero")
check("CFGetTypeID(n) != CFBooleanGetTypeID()" in summary and "parsed.isFinite" in summary
      and "1_048_576" in summary, "strict numeric parsing and response bound")
check(all(key not in summary for key in ['root["credits"]', 'root["extra_credits"]',
      'body["total_balance"]', 'body["balance_summary"]']), "check-in and Doubao/root balances never reused")
check("URLSession" not in engine and "Keychain" not in engine and "UserDefaults" not in engine,
      "production credit engine supports fully offline injected transport")
check("account(id) == pair.0" in engine and "account(acc.id) == acc" in engine
      and "flights[acc.id]?.id == flightID" in engine, "read/send/publish bound to account and flight epochs")
check("withTaskCancellationHandler" in engine and "task.cancel()" in engine
      and "flights.removeValue(forKey: id)?.task.cancel()" in engine, "parent/reset cancellation fences late replies")
check("records[id] = nil // A failed new refresh" in engine
      and "Record(error: failure)" in engine, "refresh failure never presents previous balance as current")
check("URLSession.shared" not in store and "case .credits: request = try TraeCreditProtocol.request" in store,
      "credits use existing ephemeral redirect-blocked fenced transport")
check("Task.detached(priority: .userInitiated)" in store
      and "ProviderKeychainHelper" not in ui, "Keychain remains off-main; body reads credential-free snapshots")
check("!engine.busy(id), !creditEngine.busy(id)" in store and "preparations[id] == nil" in store,
      "concurrent card refreshes are singleflight across status and credit engines")
start = store.index("if intent == .automatic { await engine.enterForeground(id) }")
end = store.index("await creditEngine.refresh(id)", start)
check(start < end and all(text in store[start:end] for text in ["!Task.isCancelled",
      "visible[id] == lease", "preparations[id] == preparation", "currentAccount(id) == account"]),
      "one entitlement refresh after entire status/claim/confirmation chain, revalidating lease and account")
for entry, boundary in [("func clear(_ id:", "/// Called when leaving foreground"),
                        ("func suspend()", "/// Detail-only scheduling"),
                        ("func setAutomatic(", "func run(")]:
    section = store[store.index(entry):store.index(boundary, store.index(entry))]
    check("creditEngine.reset" in section, "credit observations revoked by " + entry)
check("Timer" not in store and "BGTask" not in store and "Calendar" not in engine,
      "no new background scheduler or local day cache")
check("credit?.summary" in ui and "TraeCreditDisplay.usedTotal" in ui
      and "TraeCreditDisplay.amount($0.remaining)" in ui, "card values bind parsed production summary")
check('Text("Work credits")' in ui and 'Text("General credits")' in ui
      and 'ForEach(summary.orderedEndpoints' in ui, "no mixed-endpoint scalar or screenshot numbers")
check('return "—"' in engine and 'return "∞"' in engine
      and "maximumFractionDigits = 2" in engine, "unknown/unlimited and localized numeric presentation")
check("localizedDescription" not in store + engine + ui + summary,
      "only fixed error categories, no reflected vendor body or URL")
for name in ["TraeCreditSummary", "TraeCreditRefreshEngine"]:
    check(project.count("/* " + name + ".swift in Sources */") == 2
          and project.count("path = " + name + ".swift;") == 1,
          "exact Xcode source registration: " + name)
    ids = re.findall(r"^\s*([A-F0-9]+) /\* " + name + r"\.swift(?: in Sources)? \*/ =", project, re.M)
    check(len(ids) == len(set(ids)) == 2 and all(len(value) == 24 for value in ids),
          "valid unique PBX IDs: " + name)
check("python3 scripts/test_trae_credits.py --require-swift" in workflow,
      "existing workflow credit test reference now resolves to this script; CI not run")
for path in re.findall(r"python3 (scripts/test_trae[^\s]+\.py)", workflow):
    check((ROOT / path).is_file(), "workflow TRAE test entry exists: " + path)
for name in ["TraeCreditSummary.swift", "TraeCreditRefreshEngine.swift"]:
    check("src/ios/Providers/Trae/" + name in workflow, "workflow native parse input: " + name)
check("80702.a8e319359c.js" in doc and "page.718f741b13.js" in doc
      and "52598.d6f8d5eddb.js" in doc and "SHA256" in doc,
      "numeric mappings backed by local official JS evidence ledger")
labels = re.findall(r'try await test\("([^"\n]+)"', fixture)
check(len(labels) == 55 and len(labels) == len(set(labels)),
      f"{len(labels)} distinct production Swift fixture groups present (not runtime execution)")
for term in ["all six group enums", "expired seconds milliseconds and microseconds",
             "general and work never merge", "stale cross-account reply",
             "parent cancellation", "per account singleflight", "configuration epoch",
             "credential epoch ABA", "minus one means unlimited", "Doubao original units",
             "post-claim refresh", "same-account reset replacement", "parallel different-account refresh"]:
    check(term in fixture, "runtime fixture source covers: " + term)
check("URLSession(" not in fixture and "ProviderKeychainHelper" not in fixture
      and "synthetic-not-real" in fixture, "fixtures construct requests only, using synthetic credentials")
check("FileHandle.standardError.write" in fixture
      and all(term in fixture for term in ["RUN Swift credits:", "FAIL Swift credits:", "#fileID", "#line"]),
      "Swift fixture case and assertion location survive piped stdout buffering on failure")
presentation_fixture = fixture[fixture.index('try await test("official structure'):
                               fixture.index('try await test("all six official plan')]
check('Locale(identifier: "en_US")' in presentation_fixture
      and 'planText == "250 / 1,000"' in presentation_fixture
      and 'extraText == "40 / 300"' in presentation_fixture,
      "exact US grouping assertion uses en_US, not Apple's ungrouped en_US_POSIX")
fixture_json = json.loads((FIXTURES / "official-structure.json").read_text())
packs = fixture_json["user_entitlement_pack_list"]
check(fixture_json["code"] == 0 and len(packs) == 4
      and {p["entitlement_base_info"]["available_endpoint"] for p in packs} == {0, 1}
      and all(p["source_id"].startswith("synthetic-") for p in packs),
      "synthetic fixture shape has plan/extra and General/Work, not real account data")
localized = json.loads((ROOT / "src/ios/Localizable.xcstrings").read_text())["strings"]
for key in ["General credits", "Work credits", "Refresh TRAE credits and check-in status",
            "Plan and extra show used / total. General and Work credits are shown separately.",
            "Unable to read TRAE credit details. Please refresh.",
            "Some credit details were not reported by TRAE. Unknown values remain —.",
            "Credit details come from TRAE current entitlements."]:
    check(key in localized and all(lang in localized[key]["localizations"]
          for lang in ["en", "zh-Hans", "zh-Hant"]), "localized EN/zh-Hans/zh-Hant: " + key)
print(f"PASS {checks} static credit contracts (not Swift runtime execution)", flush=True)
compiler = shutil.which("swiftc")
if not compiler:
    print("SKIP Swift credits runtime: swiftc unavailable; production parser/refresh fixtures NOT compiled or executed",
          flush=True)
    if args.require_swift:
        print("FAIL --require-swift: swiftc is required", flush=True)
    raise SystemExit(1 if args.require_swift else 0)
with tempfile.TemporaryDirectory(prefix="trae-credits-offline-") as tmp:
    binary = Path(tmp) / "trae-credits-tests"
    subprocess.run([compiler, "-swift-version", "5", "-parse-as-library",
                    str(TRAE / "TraeCheckInProtocol.swift"),
                    str(TRAE / "TraeCheckInEngine.swift"),
                    str(TRAE / "TraeCreditSummary.swift"),
                    str(TRAE / "TraeCreditRefreshEngine.swift"),
                    str(FIXTURES / "main.swift"), "-o", str(binary)], check=True, timeout=180)
    subprocess.run([str(binary), str(FIXTURES / "official-structure.json")], check=True, timeout=90)
