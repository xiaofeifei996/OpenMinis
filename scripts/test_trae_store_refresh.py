#!/usr/bin/env python3
"""Offline Store wiring + production-method runtime regression tests.

python3 scripts/test_trae_store_refresh.py --static-only
python3 scripts/test_trae_store_refresh.py --require-runtime  # Swift 5+ compiler

Never accesses credentials/network. Runtime uses real ModelEntry/ModelOverrides,
SessionModelSource/Binding and Store merge/refresh/fallback methods, not a Python
reimplementation. The fixture doubles only external dependencies.
"""
from pathlib import Path
import argparse
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "src/ios"
STORE = (IOS / "Providers/ProviderConfigStore.swift").read_text()


def method(needle):
    start = STORE.index(needle)
    end = STORE.index("\n    }\n", start) + len("\n    }\n")
    return STORE[start:end]


def between(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]


checks = 0


def check(label, condition):
    global checks
    checks += 1
    if not condition:
        raise AssertionError(label)
    print("PASS " + label)


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--static-only", action="store_true")
parser.add_argument("--require-runtime", action="store_true")
args = parser.parse_args()
if args.static_only and args.require_runtime:
    parser.error("choose either --static-only or --require-runtime")

merge = method("    func replaceEntries(for instanceId:")
refs = method("    static func protectedEntryReferencesForRefresh(")
refresh = method("    func refreshModels(for instance:")
fallback = method("    static func fetchModelsWithFallback(")
trae = between(STORE, "        case (.trae, _), (.traeInternational, _):", "        case (.autoClaw, _):")
check("authority option defaults OFF", "authoritativeCatalog: Bool = false" in merge)
check("authority enabled only for Trae + successful API source",
      'let authoritativeCatalog = result.source == "api"' in refresh
      and '&& (instance.providerType == .trae || instance.providerType == .traeInternational)' in refresh
      and "authoritativeCatalog: authoritativeCatalog" in refresh)
check("failed refresh does not replace/save",
      refresh.count("replaceEntries(") == 1 and "source: .kept" in refresh
      and "replaceEntries(" not in refresh.split("} catch {", 1)[1])
check("Trae calls throwing pickerRoster", "try await TraeAPI.pickerRoster(origin: origin, headers: headers)" in trae)
check("old swallowing roster API removed from Store", "TraeAPI.roster(" not in STORE)
check("legal empty is not called a credential error", "guard !roster.isEmpty" not in trae
      and "throw ModelRefreshError.noCredential" not in trae)
check("Auto still added in Store after validated directory",
      'if !models.contains(where: { TraeAPI.isAuto($0.id) })' in trae
      and "id: TraeAPI.defaultModel" in trae and 'displayName: "Auto"' in trae
      and trae.index("try await TraeAPI.pickerRoster") < trae.index('displayName: "Auto"'))
check("Trae empty success bypasses public/built-in fallback",
      "if !models.isEmpty || isTraeCatalog" in fallback
      and fallback.index("if !models.isEmpty || isTraeCatalog") < fallback.index("ModelsDevAPI.fetchModels"))
check("Trae failure throws before fallback lookup",
      "if isTraeCatalog { throw error }" in fallback
      and fallback.index("if isTraeCatalog { throw error }") < fallback.index("ModelsDevAPI.fetchModels"))
check("other provider fallback decision remains intact", "switch ModelRefreshFallback.decide(" in fallback
      and "vendorThrew = true" in fallback and "ModelsDevAPI.enrichModels(instance.providerType.builtInModels)" in fallback)
check("collect every group/AgentLoop membership", "config.modelGroups.flatMap(\\.memberEntryIds)" in refs
      and "references.formUnion(config.agentLoopModelEntryIds)" in refs)
check("collect primary AND child session selections", "include(binding.primarySource)" in refs
      and "if let sub = binding.subModelSource { include(sub) }" in refs)
check("direct bindings protect legacy UUID AND composite key", "references.insert(modelEntryId)" in refs
      and "if let compositeKey { references.insert(compositeKey) }" in refs)
check("group session resolved entry protected even without group", "references.insert(resolvedEntryId)" in refs)
check("peer UUID migration aliases expanded", "legacyUuidToCompositeKey[reference]" in refs and "references.insert(mapped)" in refs)
check("reference collection is read-only", ".remove" not in refs and "config." not in refs.split("return references", 1)[1])
check("reference snapshot taken before replacing entries", merge.index("Self.protectedEntryReferencesForRefresh")
      < merge.index("config.modelEntries.removeAll"))
check("matched custom identity preserved in authority mode only", "isCustom: authoritativeCatalog ? (prior?.isCustom ?? false) : false" in merge)
check("all historical reference spellings protect an absent row", all(
      f"protectedReferences.contains(entry.{key})" in merge for key in ("compositeKey", "uuid", "legacyColonCompositeKey")))
check("user-modified entries protected", "let isProtected = entry.isUserModified" in merge)
check("authoritative protection precedes ordinary expiry", "if authoritativeCatalog {" in merge
      and "} else if now.timeIntervalSince(since) > Self.modelAbsenceGracePeriod" in merge)
check("first absence retained; catalog reappearance clears absence", "let since = entry.absentSince ?? now" in merge
      and "kept.absentSince = since" in merge and "absentSince: nil" in merge)
check("missing custom rows still preserved", "let remainingCustom = existing.filter { $0.isCustom" in merge
      and "absentSince: entry.absentSince" in merge)
check("authority cannot resurrect voice-template leftovers", "if !authoritativeCatalog,\n           let tpl = VoiceProviderTemplate.template" in merge)
check("authority cannot prune or reorder group/AgentLoop references", "if !authoritativeCatalog && !prunedEntryIds.isEmpty" in merge)
check("no user-delete side effects or sync extras introduced", "removeEntry(" not in merge
      and "recordTombstone(" not in merge and "markDirty(" not in merge and "extras" not in merge)
check("runtime tests extract shipping methods rather than a parallel merge algorithm", "let absentCatalog" in merge
      and "keptAbsent.append(kept)" in merge)
print(f"{checks} static checks passed")

compiler = shutil.which("swiftc")
if args.static_only:
    print("SKIP runtime: --static-only requested")
    raise SystemExit(0)
if not compiler:
    print("SKIP runtime: swiftc is unavailable; Swift runtime tests were NOT run")
    raise SystemExit(1 if args.require_runtime else 0)

support = (ROOT / "scripts/trae-store-tests/Support.swift").read_text()
main = (ROOT / "scripts/trae-store-tests/main.swift").read_text()
entries = (IOS / "Providers/ModelEntry.swift").read_text().split("\nextension ModelEntry {", 1)[0]
llm = (IOS / "Providers/LLMTypes.swift").read_text()
session_types = "enum SessionModelSource" + between(llm, "enum SessionModelSource", "// MARK: - Session Inference Config")
outcomes = between(STORE, "// BEGIN ModelRefreshOutcome", "// END ModelRefreshOutcome")
errors = "enum ModelRefreshError" + between(STORE, "enum ModelRefreshError", "// MARK: - Keychain Helper")
methods = [method("    static func collapsingRepeatedEntries("), refs, merge,
           method("    struct ModelFetchResult {"), fallback, refresh]
program = (support + "\nextension ProviderConfigStore {\n" + "\n".join(methods) + "\n}\n" + entries + session_types
           + outcomes + errors + main)
with tempfile.TemporaryDirectory(prefix="trae-store-refresh-") as tmp:
    src, binary = Path(tmp) / "main.swift", Path(tmp) / "test"
    src.write_text(program)
    subprocess.run([compiler, "-swift-version", "5", "-parse-as-library", str(src), "-o", str(binary)],
                   check=True, timeout=120)
    subprocess.run([str(binary)], check=True, timeout=30)
