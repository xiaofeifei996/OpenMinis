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


def swift_code(source):
    # Comments are not live labels or reachable presentation code.
    return re.sub(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/',
                  lambda match: match[0] if match[0].startswith('"') else '', source)


def content_entries(source):
    """Find root SwiftUI expressions without treating modifiers as new rows."""
    depth = 0
    entries = []
    for line in swift_code(source).splitlines():
        code = re.sub(r'"(?:\\.|[^"\\])*"', '""', line).strip()
        if depth == 0 and code and not code.startswith(('.', '}')):
            entries.append(re.match(r'\w+', code)[0])
        depth += sum(code.count(c) for c in '{([') - sum(code.count(c) for c in '})]')
        if depth < 0:
            raise AssertionError('unbalanced SwiftUI content')
    check(depth == 0, 'three-row content has balanced closures')
    return entries


ui = swift_code(ui)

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
      'body["credits"]', 'body["extra_credits"]']), "check-in status credits never reused as entitlement balances")
check("let reportedTraeBalance: Amount?" in summary and "let reportedCombinedBalance: Amount?" in summary
      and "reportedTraeBalance: Amount? = nil" in summary and "reportedCombinedBalance: Amount? = nil" in summary,
      "independent direct balance fields default nil for existing constructors")
check("reportedTraeBalance ?? Self.sum(endpoints.values.map(\\.remaining))" in summary,
      "pure TRAE prefers direct source then strictly sums every endpoint without compactMap")
check('traeBalance(body["balance_summary"])' in summary and 'directAmount(body["total_balance"])' in summary,
      "official TRAE source and all-source total parsed independently")
source_parser = summary[summary.index("private static func traeBalance"):summary.index("private static func directAmount")]
check('integer(row["source"]) == 1' in source_parser
      and 'return directAmount(row["total_balance"])' in source_parser
      and "sum(" not in source_parser,
      "first strict source one wins even when its amount is invalid; no duplicate summing")
direct_parser = summary[summary.index("private static func directAmount"):summary.index("private static func aggregate")]
check("value as? NSNumber" in direct_parser and "CFGetTypeID(raw) != CFBooleanGetTypeID()" in direct_parser
      and "n.isFinite" in direct_parser and "n == -1" in direct_parser and "n >= 0" in direct_parser
      and "number(" not in direct_parser and "String" not in direct_parser,
      "direct ns-style amount requires finite nonboolean JSON number >=0 or unlimited -1")
check('["user_entitlement_pack_list", "balance_summary", "total_balance"].allSatisfy({ root[$0] == nil })' in summary,
      "nested data rejects all root-level pack and balance conflicts, including null")
check('if let value = body["user_entitlement_pack_list"], !(value is NSNull)' in summary
      and 'guard let list = value as? [Any] else { throw Failure.invalidResponse }' in summary
      and "reportedTraeBalance != nil || reportedCombinedBalance != nil" in summary,
      "missing/null packlist needs valid direct balance; explicitly malformed lists always rejected")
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
rows = ui[ui.index('Section {') + len('Section {'):ui.index('} header:')]
check(content_entries(rows) == ['HStack', 'Button', 'Toggle'],
      'exactly three unconditional entries: remaining, daily, automatic; no optional fourth row')
check(re.findall(r'(?:Text|Toggle)\("([^"\\]+)"', rows)
      == ['Remaining credits', 'Daily check-in', 'Automatic daily check-in']
      and rows.count('Text(') == 4 and rows.count('Button {') == 1 and rows.count('Toggle(') == 1,
      'only permanent functional labels, one remaining amount and one check-in state')
check('TraeCreditDisplay.amount(credit?.summary?.traeRemainingBalance)' in rows,
      'the single remaining amount binds only pure TRAE balance, never combined all-source total')
check(not any(term in rows for term in [
    'creditRow(', 'creditValues(', 'TraeCreditDisplay.usedTotal', 'orderedEndpoints',
    'reportedCombinedBalance', 'Plan credits', 'Extra credits', 'General credits', 'Work credits',
    'Total credits (all sources)', 'Base + plan bonus', 'Purchased + platform rewards',
    'statusCredits', 'Check-in status credits', 'reward(', 'streak(', 'Check-in streak',
    'Queries when this detail page', 'Plan and extra show used / total.', 'Credit details come from',
    'hasUnreportedValues', 'Some credit details were not reported']),
      'three-row content excludes category/detail/reward/streak and explanatory rows')
check(not any(term in ui for term in [
    'creditRow(', 'creditValues(', 'TraeCreditDisplay.usedTotal', 'orderedEndpoints',
    'reportedCombinedBalance', 'Plan credits', 'Extra credits', 'General credits', 'Work credits',
    'Total credits (all sources)', 'Base + plan bonus', 'Purchased + platform rewards',
    'statusCredits', 'Check-in status credits', 'reward(', 'streak(', 'Check-in streak',
    'Plan and extra', 'Credit details come from', 'hasUnreportedValues', 'Some credit details were not reported']),
      'deleted categories/all-source/used-total prose and fabricated TRAE rewards/streaks stay absent globally')
row_heights = re.findall(r'\.frame\(minHeight:\s*(\d+)\)', ui)
check(len(row_heights) == 3 and set(row_heights) == {'36'}
      and len(re.findall(r'\.frame\(minHeight:\s*36\)', rows)) == 3
      and not re.search(r'\.frame\([^)]*\bheight\s*:', rows),
      'three content entries each retain 36-point minimum height with no fixed-height clipping')
check(not re.search(r'private func \w+\([^{}]*-> some View', ui),
      'no unused category or multi-endpoint view helper can reintroduce extra presentation')
header = ui[ui.index('} header:'):ui.index('} footer:')]
check('Text("Credits")' in header and 'arrow.clockwise' in header and 'ZStack' in header
      and 'ProgressView()' in header and '.frame(width: 24, height: 24)' in header
      and 'intent: .status' in header,
      'read-only header refresh and busy spinner keep their stable 24-point slot')
footer = ui[ui.index('} footer:'):ui.index('.task(id: observationKey)')]
check('if let message = message(record)' in footer and 'Text(message)' in footer
      and 'reservesSpace:' not in footer,
      'footer retains optional safe error/auth status without reserved empty or success lines')
international_footer, domestic_footer = footer.split('} else {', 1)
check('if international {' in international_footer
      and 'Text("Check-in is not available for TRAE international yet.")' in international_footer
      and 'Text("Queries when this detail page is visible in the foreground; checks in automatically if enabled and not checked in.")' in domestic_footer,
      'TRAE full real foreground/automatic explanation and international-only explanation are not shortened')
footer_texts = re.findall(r'\bText\([^\n]*(?:\n\s*\.[^\n]+)*', footer)
check(bool(footer_texts) and all(re.search(r'\.fixedSize\(horizontal:\s*false,\s*vertical:\s*true\)', text)
                               for text in footer_texts)
      and not re.search(r'\.(?:lineLimit|truncationMode|clipped|clipShape|mask|minimumScaleFactor)\b', footer)
      and not re.search(r'\.frame\([^)]*\b(?:height|minHeight|maxHeight)\s*:', footer),
      'all TRAE explanation/status Texts grow vertically without line limits or height clipping')
check(not re.search(r'\b(?:Button|Toggle|Link|NavigationLink)\b', footer)
      and not any(term in footer for term in ['statusCredits', 'reward', 'streak', 'store.run(', 'setAutomatic(',
                                             'traeRemainingBalance', 'Plan and extra']),
      'TRAE footer stays explanatory, never a new entry or fabricated reward/streak/balance display')
message = ui[ui.index('private func message('):]
check(re.search(r'private func message\(_ record: TraeCheckInEngine\.Record\?\) -> String\?', message)
      and re.search(r'return nil\s*\}\s*\}\s*$', message)
      and not re.search(r'return\s+"\s*"', message),
      'healthy TRAE footer ends with nil, never a placeholder or entitlement explanation')
check(not re.search(r'\b(?:URLSession|URLRequest|ProviderKeychainHelper|Keychain|Timer|BGTaskScheduler)\b', ui)
      and 'engine.run(' not in ui
      and ui.count('store.run(instance.id, intent: .manual)') == 1
      and ui.count('store.run(instance.id, intent: .status)') == 1,
      'UI only uses existing Store actions; no new network, Keychain or scheduler entry')
check('Text(status(record))' in rows
      and 'record?.checkedIn' in ui[ui.index('private func status('):ui.index('private func message(')]
      and 'Calendar' not in ui and 'Date()' not in ui,
      'daily status remains server-confirmed, not a fabricated local-day state')
check(len(re.findall(r'\.disabled\(international\s*\|\|', rows)) == 2
      and 'instance.providerType == .traeInternational' in ui
      and re.search(r'get:\s*\{\s*!international\s*&&', rows)
      and re.search(r'set:\s*\{\s*guard !international else \{ return \}', rows)
      and rows.index('guard !international else { return }') < rows.index('intent: .manual')
      and 'configuration.eligible' in (TRAE / 'TraeCheckInConfigurationGate.swift').read_text()
      and 'credential.eligible && !hasManualOverride' in store,
      'international daily/auto are disabled even with stale opt-in; binding, action and real-request gates remain')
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
check("python3 scripts/test_trae_credits.py --require-swift" in workflow
      and "- fix/checkin-three-functions-20261206" in workflow
      and "- fix/checkin-full-notes-20261206" in workflow,
      "three-function and full-notes branches are wired to required credit fixtures; CI not run")
for path in re.findall(r"python3 (scripts/test_trae[^\s]+\.py)", workflow):
    check((ROOT / path).is_file(), "workflow TRAE test entry exists: " + path)
for name in ["TraeCreditSummary.swift", "TraeCreditRefreshEngine.swift"]:
    check("src/ios/Providers/Trae/" + name in workflow, "workflow native parse input: " + name)
check("80702.a8e319359c.js" in doc and "page.718f741b13.js" in doc
      and "52598.d6f8d5eddb.js" in doc and "SHA256" in doc,
      "numeric mappings backed by local official JS evidence ledger")
labels = re.findall(r'try await test\("([^"\n]+)"', fixture)
check(len(labels) == 74 and len(labels) == len(set(labels)),
      f"{len(labels)} distinct production Swift fixture groups present (not runtime execution)")
for term in ["all six group enums", "expired seconds milliseconds and microseconds",
             "direct TRAE source balance wins", "unknown category product and scope",
             "TRAE and combined balances stay distinct", "source two and combined total alone",
             "first duplicate source wins", "source requires a nonboolean integer",
             "direct zero minus one fractional", "direct strings Bool null",
             "malformed balance summary", "without absent or null packlist",
             "missing packlist without any legal direct balance", "explicit malformed packlist",
             "raw and nested direct balance", "root data conflicts", "cannot bypass HTTP code",
             "direct overflow", "absent direct balance strictly aggregates",
             "preserves unknown in either General or Work", "rejects overflow and empty",
             "general and work never merge", "stale cross-account reply",
             "parent cancellation", "per account singleflight", "configuration epoch",
             "credential epoch ABA", "minus one means unlimited", "Doubao original units",
             "post-claim refresh", "same-account reset replacement", "parallel different-account refresh"]:
    check(term in fixture, "runtime fixture source covers: " + term)
for name, next_name in [
        ("failed refresh clears previous balance", "malformed entitlement does not invent"),
        ("stale cross-account reply", "credential epoch ABA"),
        ("preexisting account observations hide", "post-claim refresh")]:
    section = fixture[fixture.index('try await test("' + name):fixture.index('try await test("' + next_name)]
    check("reportedTraeBalance" in section and "reportedCombinedBalance" in section,
          "new direct fields covered by refresh/account fence: " + name)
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
# Derive every live Text/Toggle/status/error key; do not keep deleted display
# features alive by asserting a hardcoded list of their localization keys.
keys = set(re.findall(r'(?:Text|Toggle|Label)\("([^"\\]+)"', ui))
keys.update(re.findall(r'String\(localized: "([^"\\]+)"', ui))
check({'Remaining credits', 'Daily check-in', 'Automatic daily check-in'} <= keys,
      'required functional labels are live UI literals')
for key in sorted(keys):
    translations = localized.get(key, {}).get('localizations', {})
    check(all(translations.get(lang, {}).get('stringUnit', {}).get('value', '').strip()
              for lang in ['en', 'zh-Hans', 'zh-Hant']),
          'nonempty localized EN/zh-Hans/zh-Hant live label/status: ' + key)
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
