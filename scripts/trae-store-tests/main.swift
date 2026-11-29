// Runs against extracted production Store methods + real ModelEntry and bindings.
var checks = 0
var failures = 0
func check(_ label: String, _ ok: Bool) {
    checks += 1
    if !ok { failures += 1 }
    print("\(ok ? "PASS" : "FAIL") \(label)")
}
func model(_ id: String) -> LLMModel {
    LLMModel(id: id, displayName: "API \(id)", provider: "offline", contextWindow: 200_000)
}
func entry(_ id: String, instance: String = "trae", custom: Bool = false,
           overrides: ModelOverrides = ModelOverrides(), hidden: Bool = false,
           absent: Date? = nil) -> ModelEntry {
    ModelEntry(uuid: "uuid-\(instance)-\(id)", providerInstanceId: instance, model: model(id),
               overrides: overrides, isCustom: custom, isHidden: hidden,
               userModifiedAt: overrides.isEmpty ? nil : Date(timeIntervalSince1970: 1234),
               absentSince: absent)
}
func makeStore(_ entries: [ModelEntry]) -> ProviderConfigStore {
    ProviderConfigStore(ProviderConfig(instances: [ProviderInstance(id: "trae")], modelEntries: entries))
}
func find(_ store: ProviderConfigStore, _ id: String) -> ModelEntry? {
    store.config.modelEntries.first { $0.baseModel.id == id && $0.providerInstanceId == "trae" }
}

@main struct TraeStoreRefreshTests {
    static func main() async {
        let old = Date().addingTimeInterval(-10 * 24 * 60 * 60)
        let previous = (0..<33).map { entry("stale-\($0)") }
        let fresh = [model("auto"), model("current-a"), model("current-b")]
        let store = makeStore(previous)
        let diff = store.replaceEntries(for: "trae", models: fresh, authoritativeCatalog: true)
        check("33 untouched discoveries converge immediately to the returned catalog, no count constant",
              store.config.modelEntries.map(\.baseModel.id) == fresh.map(\.id))
        check("authoritative diff counts immediate removals", diff.removed == 33 && diff.unlisted == 0 && diff.total == fresh.count)
        check("catalog maintenance does not create deletion tombstones", store.config.deletedModelEntries == ["already-deleted"])
        check("one coherent save", store.saveCount == 1)
        let repeatDiff = store.replaceEntries(for: "trae", models: fresh, authoritativeCatalog: true)
        check("identical official catalog is idempotent", repeatDiff.added == 0 && repeatDiff.removed == 0 && store.config.modelEntries.count == fresh.count)

        let marked = entry("modified", overrides: ModelOverrides(displayName: "Mine", maxOutputTokens: 81,
                                                                 contextWindow: 999, supportsReasoning: false,
                                                                 temperature: 0.2, customHeaders: [:]), absent: old)
        let hidden = entry("hidden", hidden: true, absent: old)
        let groupKey = entry("group-key"), groupUUID = entry("group-uuid")
        let groupAlias = entry("group-alias"), groupColon = entry("group-colon")
        let loopKey = entry("loop-key"), loopUUID = entry("loop-uuid"), loopAlias = entry("loop-alias")
        let mainKey = entry("main-key"), mainUUID = entry("main-uuid")
        let subKey = entry("sub-key"), subUUID = entry("sub-uuid")
        let resolvedMain = entry("resolved-main"), resolvedSub = entry("resolved-sub")
        let matchedCustom = entry("matched-custom", custom: true,
                                  overrides: ModelOverrides(displayName: "Custom title", topP: 0.8), absent: old)
        let missingCustom = entry("missing-custom", custom: true)
        let protected = [marked, hidden, groupKey, groupUUID, groupAlias, groupColon,
                         loopKey, loopUUID, loopAlias, mainKey, mainUUID, subKey, subUUID,
                         resolvedMain, resolvedSub, matchedCustom, missingCustom]
        let other = entry("other-provider", instance: "other")
        let guarded = makeStore(protected + [entry("discard"), other])
        guarded.config.modelGroups = [
            ModelGroup(name: "second", memberEntryIds: [groupUUID.uuid, groupKey.id, "peer-uuid", groupColon.legacyColonCompositeKey, groupUUID.uuid],
                       removedMembers: ["gone": old], addedMembers: [groupUUID.uuid: old]),
            ModelGroup(name: "first", memberEntryIds: [groupKey.id])
        ]
        guarded.config.agentLoopModelEntryIds = [loopUUID.uuid, loopKey.id, "loop-peer", loopUUID.uuid]
        guarded.config.sessionBindings = [
            "one": SessionModelBinding(sessionId: "one",
                primarySource: .directEntry(modelEntryId: mainUUID.uuid, compositeKey: mainKey.id),
                subModelSource: .directEntry(modelEntryId: subUUID.uuid, compositeKey: subKey.id)),
            "two": SessionModelBinding(sessionId: "two",
                primarySource: .group(groupId: "missing-group", resolvedEntryId: resolvedMain.id),
                subModelSource: .group(groupId: "missing-group", resolvedEntryId: resolvedSub.uuid))
        ]
        guarded.legacyUuidToCompositeKey = ["peer-uuid": groupAlias.id, "loop-peer": loopAlias.id]
        let groupsBefore = guarded.config.modelGroups
        let loopBefore = guarded.config.agentLoopModelEntryIds
        let bindingsBefore = guarded.config.sessionBindings
        let incoming = [model("matched-custom"), model("brand-new")]
        GroupOrderLog.calls = 0
        let guardedDiff = guarded.replaceEntries(for: "trae", models: incoming, authoritativeCatalog: true)
        for original in protected {
            let kept = find(guarded, original.baseModel.id)
            check("protect \(original.baseModel.id)", kept != nil && kept?.uuid == original.uuid
                && kept?.overrides == original.overrides && kept?.isCustom == original.isCustom
                && kept?.isHidden == original.isHidden && kept?.userModifiedAt == original.userModifiedAt)
            if !original.isCustom {
                check("missing protected catalog entry is unavailable: \(original.baseModel.id)", kept?.absentSince != nil)
            }
        }
        check("old modified/hidden entries never expire in authority mode",
              find(guarded, "modified")?.absentSince == old && find(guarded, "hidden")?.absentSince == old)
        check("matched custom identity retained and absence cleared", find(guarded, "matched-custom")?.isCustom == true
              && find(guarded, "matched-custom")?.absentSince == nil)
        check("missing custom is not newly marked unavailable", find(guarded, "missing-custom")?.absentSince == nil)
        check("unprotected missing automatic entry removed", find(guarded, "discard") == nil)
        check("other provider untouched", guarded.config.modelEntries.contains(other))
        check("group order, member spellings, duplicates and membership tombstones unchanged", guarded.config.modelGroups == groupsBefore)
        check("AgentLoop order, duplicates and raw references unchanged", guarded.config.agentLoopModelEntryIds == loopBefore)
        check("primary/sub direct/group session bindings unchanged", guarded.config.sessionBindings == bindingsBefore)
        check("no group prune event or deletion tombstone", GroupOrderLog.calls == 0
              && guarded.config.deletedModelEntries == ["already-deleted"])
        check("diff separates protected missing entries from actual removals",
              guardedDiff.removed == 1 && guardedDiff.unlisted == protected.filter { !$0.isCustom }.count)
        let firstAbsence = find(guarded, "main-key")?.absentSince
        _ = guarded.replaceEntries(for: "trae", models: incoming, authoritativeCatalog: true)
        check("repeated missing retains the original absence timestamp", find(guarded, "main-key")?.absentSince == firstAbsence)
        _ = guarded.replaceEntries(for: "trae", models: incoming + [model("main-key")], authoritativeCatalog: true)
        check("returning protected model clears absence", find(guarded, "main-key")?.absentSince == nil)

        let ordinary = makeStore([entry("recent"), entry("expired", absent: old),
                                  entry("matched-custom", custom: true)])
        let ordinaryDiff = ordinary.replaceEntries(for: "trae", models: [model("matched-custom")])
        check("default remains non-authoritative: recent automatic miss kept for grace",
              find(ordinary, "recent")?.absentSince != nil && ordinaryDiff.unlisted == 1)
        check("default still expires old absence", find(ordinary, "expired") == nil && ordinaryDiff.removed == 1)
        check("default retains old custom-to-catalog conversion", find(ordinary, "matched-custom")?.isCustom == false)
        let emptyStore = makeStore([entry("automatic"), entry("custom", custom: true), hidden])
        _ = emptyStore.replaceEntries(for: "trae", models: [], authoritativeCatalog: true)
        check("valid empty authoritative catalog removes only automatic unprotected rows",
              find(emptyStore, "automatic") == nil && find(emptyStore, "custom") != nil && find(emptyStore, "hidden") != nil)
        let duplicateStore = makeStore([entry("same", custom: true)])
        let duplicateDiff = duplicateStore.replaceEntries(for: "trae", models: [model("same"), model("same")], authoritativeCatalog: true)
        check("duplicate incoming ids remain deduplicated", duplicateDiff.total == 1 && duplicateStore.config.modelEntries.count == 1)
        check("deduplicated match keeps prior UUID/custom", find(duplicateStore, "same")?.uuid == "uuid-trae-same"
              && find(duplicateStore, "same")?.isCustom == true)
        let voice = entry("voice", absent: old)
        VoiceProviderTemplate.mock = VoiceProviderTemplate(mockModels: [LLMModel(
            id: "voice", displayName: "voice", provider: "offline", modalityOverride: .audioOutput)])
        let ordinaryVoice = makeStore([voice])
        _ = ordinaryVoice.replaceEntries(for: "trae", models: [])
        check("ordinary providers still retain expired voice template seeds", find(ordinaryVoice, "voice") != nil)
        let officialVoice = makeStore([voice])
        _ = officialVoice.replaceEntries(for: "trae", models: [], authoritativeCatalog: true)
        check("voice template cannot resurrect unprotected authoritative miss", find(officialVoice, "voice") == nil)
        VoiceProviderTemplate.mock = nil

        enum OfflineFailure: Error { case directoryFailed }
        for provider in [ProviderType.trae, .traeInternational] {
            var instance = ProviderInstance(id: "trae")
            instance.providerType = provider
            ModelsDevAPI.catalog = [model("wrong-public-id")]
            ModelsDevAPI.builtIn = [model("wrong-builtin-id")]
            ModelsDevAPI.calls = 0
            ProviderConfigStore.fetched = .success([])
            do {
                let empty = try await ProviderConfigStore.fetchModelsWithFallback(instance)
                check("legal empty Trae fetch succeeds as API", empty.source == "api" && empty.models.isEmpty && empty.vendorError == nil)
            } catch { check("legal empty Trae fetch must not throw", false) }
            check("legal empty never probes models.dev", ModelsDevAPI.calls == 0)
            ProviderConfigStore.fetched = .failure(OfflineFailure.directoryFailed)
            do {
                _ = try await ProviderConfigStore.fetchModelsWithFallback(instance)
                check("failed Trae fetch must throw, not fallback", false)
            } catch { check("failed Trae fetch throws original failure", error is OfflineFailure) }
            check("failed Trae fetch never probes models.dev", ModelsDevAPI.calls == 0)
            let failed = makeStore([entry("keep", absent: old)])
            let before = failed.config.modelEntries
            let keptOutcome = await failed.refreshModels(for: instance)
            check("failed Trae refresh keeps entries and absence without save",
                  keptOutcome.source == .kept && failed.config.modelEntries == before && failed.saveCount == 0)
            ProviderConfigStore.fetched = .success([model("api-official")])
            let success = makeStore(previous)
            let outcome = await success.refreshModels(for: instance)
            check("successful Trae API refresh actually opts into authority",
                  outcome.source == .vendor && outcome.diff.removed == previous.count
                  && success.config.modelEntries.map(\.baseModel.id) == ["api-official"])
        }
        var openAI = ProviderInstance(id: "trae")
        openAI.providerType = .openAI
        ProviderConfigStore.fetched = .success([model("api-openai")])
        let normalAPI = makeStore([entry("ordinary-old")])
        let normalOutcome = await normalAPI.refreshModels(for: openAI)
        check("non-Trae successful API is not authoritative", normalOutcome.source == .vendor
              && normalOutcome.diff.removed == 0 && find(normalAPI, "ordinary-old")?.absentSince != nil)
        ProviderConfigStore.fetched = .success([])
        do {
            let result = try await ProviderConfigStore.fetchModelsWithFallback(openAI)
            check("non-Trae empty still falls back to models.dev", result.source == "models.dev" && result.models.map(\.id) == ["wrong-public-id"])
        } catch { check("non-Trae catalog fallback should succeed", false) }
        let normalFallback = makeStore([entry("fallback-old")])
        let fallbackOutcome = await normalFallback.refreshModels(for: openAI)
        check("fallback does not opt into authority", fallbackOutcome.source == .modelsDev
              && fallbackOutcome.diff.removed == 0 && find(normalFallback, "fallback-old")?.absentSince != nil)
        print("\(checks) runtime checks; \(failures) failure(s)")
        exit(failures == 0 ? 0 : 1)
    }
}
