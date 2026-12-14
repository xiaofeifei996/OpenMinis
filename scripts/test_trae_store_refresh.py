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
rules = between(STORE, "// BEGIN ModelListReconcile", "// END ModelListReconcile")
fetch_result = method("    struct ModelFetchResult {")
check("authority defaults to partial on merge and fallback", 'authority: ModelListAuthority = .partial' in merge
      and 'authority: ModelListAuthority = .partial' in fetch_result)
check("only complete vendor responses can request deletion",
      'case .vendor(let complete):' in fallback and 'authority: complete ? .complete : .partial' in fallback
      and fallback.count('authority:') == 1 and 'authority: result.authority' in refresh
      and 'localEntryCount: held' in refresh and 'var kind: Kind = .vendor(complete: true)' in rules)
check("Trae protection requires complete authority and one of the two Trae sites",
      'let authoritativeCatalog = authority == .complete' in merge
      and '&& (instance.providerType == .trae || instance.providerType == .traeInternational)' in merge
      and 'let isTraeCatalog = instance.providerType == .trae || instance.providerType == .traeInternational' in fallback)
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
check("legal empty becomes Auto; unexpected empty fetch fails before catalog lookup",
      'return FetchedModelList(models: models)' in trae
      and fallback.index('if isTraeCatalog && list.models.isEmpty { throw TraeAPI.DirectoryError.unavailable }')
      < fallback.index('if !list.models.isEmpty') < fallback.index('ModelsDevAPI.fetchModels'))
check("Trae failure throws before fallback lookup",
      "if isTraeCatalog { throw error }" in fallback
      and fallback.index("if isTraeCatalog { throw error }") < fallback.index("ModelsDevAPI.fetchModels"))
check("other provider fallback decision remains intact", "switch ModelRefreshFallback.decide(" in fallback
      and "vendorThrew = true" in fallback and "ModelsDevAPI.enrichModels(substituteBuiltIn(for: instance))" in fallback
      and 'if localEntryCount > 0 { return .kept }' in STORE)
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
check("matched custom identity preserved for both authorities", "isCustom: prior?.isCustom ?? false" in merge)
check("all historical reference spellings protect an absent row", all(
      f"protectedReferences.contains(entry.{key})" in merge for key in ("compositeKey", "uuid", "legacyColonCompositeKey")))
check("user-modified entries protected", "let isProtected = entry.isUserModified" in merge)
check("only complete nonempty lists may delete missing rows",
      'guard authority == .complete, !listed.isEmpty else { return [] }' in rules
      and 'ModelListReconcile.modelIdsToDelete(' in merge and 'authority: authority)' in merge)
check("protected rows excluded before deletions",
      merge.index('if authoritativeCatalog {') < merge.index('if isProtected { deletedModelIds.remove(entry.baseModel.id) }')
      < merge.index('let unnamed = existing.filter'))
check("preserve missing rows and replace returning rows without duplicates",
      '!afterSet.contains($0.baseModel.id) && !deletedModelIds.contains($0.baseModel.id)' in merge
      and 'config.modelEntries.append(contentsOf: keptEntries)' in merge and 'absentSince' not in merge)
check("custom rows and existing voice seeds are never deleted",
      '!$0.isCustom && !listed.contains($0.modelId) && !seeds.contains($0.modelId)' in rules
      and 'seeds: Set(templateModalityById.keys)' in merge and 'guard entry.isCustom else { return entry }' in merge)
check("authority cannot prune or reorder group/AgentLoop references", "if !authoritativeCatalog && !prunedEntryIds.isEmpty" in merge)
check("no explicit user deletion or unrelated extras", "removeEntry(" not in merge
      and "markDirty(" not in merge and "extras" not in merge)
check("only pruned IDs tombstoned, surviving IDs cleared",
      'existingEntryIds.subtracting(survivingEntryIds)' in merge
      and 'config.deletedModelEntries.removeAll { survivingEntryIds.contains($0.id) }' in merge
      and 'Self.recordTombstone(in: &config.deletedModelEntries, ids: Array(prunedEntryIds))' in merge
      and 'if !deletedEntries.isEmpty { Self.markEntriesDeleted(deletedEntries) }' in merge)

support = (ROOT / "scripts/trae-store-tests/Support.swift").read_text()
main = (ROOT / "scripts/trae-store-tests/main.swift").read_text()
entries = (IOS / "Providers/ModelEntry.swift").read_text().split("\nextension ModelEntry {", 1)[0]
llm = (IOS / "Providers/LLMTypes.swift").read_text()
session_types = "enum SessionModelSource" + between(llm, "enum SessionModelSource", "// MARK: - Session Inference Config")
outcomes = between(STORE, "// BEGIN ModelRefreshOutcome", "// END ModelRefreshOutcome")
errors = "enum ModelRefreshError" + between(STORE, "enum ModelRefreshError", "// MARK: - Keychain Helper")
def declaration(text, start, end="\n    }"):
    if text.count(start) != 1:
        raise AssertionError(f"non-unique declaration: {start}")
    i = text.index(start)
    return text[i:text.index(end, i) + len(end)]


api = (IOS / 'Providers/Trae/TraeAPI.swift').read_text()
trae_types = '\n'.join([declaration(api, '    static let defaultModel = ', '\n'),
                        declaration(api, '    static func isAuto('), declaration(api, '    struct Entry:')])
picker = trae[trae.index('            let roster = try await TraeAPI.pickerRoster'):]
support = support.replace('__PICKER__', picker).replace('__TRAE_TYPES__', trae_types)
tombstone = declaration(STORE, 'struct ProviderConfigTombstone:', '\n}')
methods = [method('    private static func dictByIdLastWins<T>('), method('    static func recordTombstone('),
           method('    static func collapsingRepeatedEntries('), refs, merge, fetch_result, fallback, refresh]
program = '\n'.join([support, 'extension ProviderConfigStore {', *methods, '}', tombstone, entries,
                     session_types, rules, outcomes, errors, main])
check('runtime extracts each shipping method and the real Auto mapping once',
      all(program.count(part) == 1 for part in [*methods, rules, picker, entries, session_types]))
check('no unresolved placeholders or pre-migration fixture APIs', all(key not in program for key in
      ['__PICKER__', '__TRAE_TYPES__', 'authoritativeCatalog: true', '.unlisted']))
# 1.16 persists local absence on ModelEntry. Only the shipping type may use
# the field; neither the refresh policy nor its test doubles should drive it.
entry_type = declaration(entries, 'struct ModelEntry:', '\n}')
check('local absence is confined to the shipping ModelEntry',
      'var absentSince: Date?' in entry_type and 'absentSince: Date? = nil' in entry_type
      and program.count('absentSince') == entry_type.count('absentSince'))
print(f"{checks} static checks passed")
compiler = shutil.which('swiftc')
if args.static_only:
    print('SKIP runtime: --static-only requested')
    raise SystemExit(0)
if not compiler:
    print('Swift runtime tests NOT run: swiftc is unavailable')
    raise SystemExit(1 if args.require_runtime else 0)
with tempfile.TemporaryDirectory(prefix="trae-store-refresh-") as tmp:
    src, binary = Path(tmp) / "main.swift", Path(tmp) / "test"
    src.write_text(program)
    subprocess.run([compiler, "-swift-version", "5", "-parse-as-library", str(src), "-o", str(binary)],
                   check=True, timeout=120)
    subprocess.run([str(binary)], check=True, timeout=30)
