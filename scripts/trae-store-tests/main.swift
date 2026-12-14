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
           overrides: ModelOverrides = ModelOverrides(), hidden: Bool = false) -> ModelEntry {
    ModelEntry(uuid: "uuid-\(instance)-\(id)", providerInstanceId: instance, model: model(id),
               overrides: overrides, isCustom: custom, isHidden: hidden,
               userModifiedAt: overrides.isEmpty ? nil : Date(timeIntervalSince1970: 1234))
}
func makeStore(_ entries: [ModelEntry], instance: ProviderInstance = ProviderInstance(id: "trae")) -> ProviderConfigStore {
    ProviderConfigStore(ProviderConfig(instances: [instance], modelEntries: entries))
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
        let diff = store.replaceEntries(for: "trae", models: fresh, authority: .complete)
        check("33 untouched discoveries converge immediately to the returned catalog, no count constant",
              store.config.modelEntries.map(\.baseModel.id) == fresh.map(\.id))
        check("complete catalog immediate diff", diff == ModelListDiff(total: fresh.count, added: fresh.count, removed: 33))
        let expectedRemoved = Set(previous.map(\.id))
        check("only deleted entries tombstoned; unrelated tombstone retained",
              Set(store.config.deletedModelEntries.map(\.id)) == expectedRemoved.union(["already-deleted"])
              && store.config.deletedModelEntries.count == expectedRemoved.count + 1)
        check("sync sees exactly the deleted discoveries", ProviderConfigStore.deleted == previous)
        check("one coherent save", store.saveCount == 1)
        let repeatDiff = store.replaceEntries(for: "trae", models: fresh, authority: .complete)
        check("identical official catalog is idempotent", repeatDiff.added == 0 && repeatDiff.removed == 0 && store.config.modelEntries.count == fresh.count)

        check("no additional sync deletes on repeat", ProviderConfigStore.deleted == previous)
        ProviderConfigStore.deleted = []
        let marked = entry("modified", overrides: ModelOverrides(displayName: "Mine", maxOutputTokens: 81,
                                                                 contextWindow: 999, supportsReasoning: false,
                                                                 temperature: 0.2, customHeaders: [:]))
        let hidden = entry("hidden", hidden: true)
        let groupKey = entry("group-key"), groupUUID = entry("group-uuid")
        let groupAlias = entry("group-alias"), groupColon = entry("group-colon")
        let loopKey = entry("loop-key"), loopUUID = entry("loop-uuid"), loopAlias = entry("loop-alias")
        let mainKey = entry("main-key"), mainUUID = entry("main-uuid")
        let subKey = entry("sub-key"), subUUID = entry("sub-uuid")
        let resolvedMain = entry("resolved-main"), resolvedSub = entry("resolved-sub")
        let matchedCustom = entry("matched-custom", custom: true,
                                  overrides: ModelOverrides(displayName: "Custom title", topP: 0.8))
        let missingCustom = entry("missing-custom", custom: true)
        let protected = [marked, hidden, groupKey, groupUUID, groupAlias, groupColon,
                         loopKey, loopUUID, loopAlias, mainKey, mainUUID, subKey, subUUID,
                         resolvedMain, resolvedSub, matchedCustom, missingCustom]
        let other = entry("other-provider", instance: "other")
        let guarded = makeStore(protected + [entry("discard"), other])
        guarded.config.deletedModelEntries.append(ProviderConfigTombstone(id: mainKey.id, deletedAt: old))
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
        let guardedDiff = guarded.replaceEntries(for: "trae", models: incoming, authority: .complete)
        for original in protected {
            let kept = find(guarded, original.baseModel.id)
            check("protect \(original.baseModel.id)", kept != nil && kept?.uuid == original.uuid
                && kept?.overrides == original.overrides && kept?.isCustom == original.isCustom
                && kept?.isHidden == original.isHidden && kept?.userModifiedAt == original.userModifiedAt)
        }
        check("preserved set includes no duplicates", guarded.config.modelEntries.count == protected.count + 2)
        check("missing custom unchanged", find(guarded, "missing-custom") == missingCustom)
        check("unprotected missing automatic entry removed", find(guarded, "discard") == nil)
        check("other provider untouched", guarded.config.modelEntries.contains(other))
        check("group order, member spellings, duplicates and membership tombstones unchanged", guarded.config.modelGroups == groupsBefore)
        check("AgentLoop order, duplicates and raw references unchanged", guarded.config.agentLoopModelEntryIds == loopBefore)
        check("primary/sub direct/group session bindings unchanged", guarded.config.sessionBindings == bindingsBefore)
        let discarded = entry("discard")
        check("no group prune; tombstones reflect only missing unprotected entries", GroupOrderLog.calls == 0
              && Set(guarded.config.deletedModelEntries.map(\.id)) == ["already-deleted", discarded.id]
              && ProviderConfigStore.deleted == [discarded])
        check("only one actual removal", guardedDiff == ModelListDiff(total: 2, added: 1, removed: 1))
        let priorIds = guarded.config.modelEntries.map(\.uuid)
        let unchanged = guarded.replaceEntries(for: "trae", models: incoming, authority: .complete)
        check("protected refresh idempotent", unchanged.added == 0 && unchanged.removed == 0
              && guarded.config.modelEntries.map(\.uuid) == priorIds && ProviderConfigStore.deleted == [discarded])
        var restored = model("main-key")
        restored.contextWindow = 199999
        _ = guarded.replaceEntries(for: "trae", models: incoming + [restored], authority: .complete)
        check("return updates protected model once and preserves identity",
              find(guarded, "main-key")?.uuid == mainKey.uuid && find(guarded, "main-key")?.baseModel == restored
              && guarded.config.modelEntries.filter { $0.id == mainKey.id }.count == 1)

        let ordinary = makeStore([entry("recent"), entry("other-missing"), matchedCustom])
        let ordinaryDiff = ordinary.replaceEntries(for: "trae", models: [model("matched-custom")])
        check("partial retains every absent automatic row", ordinaryDiff.removed == 0
              && find(ordinary, "recent") != nil && find(ordinary, "other-missing") != nil)
        check("partial retains custom settings and identity", find(ordinary, "matched-custom") == matchedCustom)
        let emptyStore = makeStore([entry("automatic"), missingCustom, hidden])
        let beforeEmpty = emptyStore.config.modelEntries
        let emptyDiff = emptyStore.replaceEntries(for: "trae", models: [], authority: .complete)
        check("raw empty list never grants deletion authority", emptyDiff.removed == 0 && beforeEmpty == emptyStore.config.modelEntries)
        let duplicateStore = makeStore([entry("same", custom: true)])
        let duplicateDiff = duplicateStore.replaceEntries(for: "trae", models: [model("same"), model("same")], authority: .complete)
        check("duplicate incoming ids remain deduplicated", duplicateDiff.total == 1 && duplicateStore.config.modelEntries.count == 1)
        check("deduplicated match keeps prior UUID/custom", find(duplicateStore, "same")?.uuid == "uuid-trae-same"
              && find(duplicateStore, "same")?.isCustom == true)
        let voice = entry("voice")
        VoiceProviderTemplate.mock = VoiceProviderTemplate(mockModels: [LLMModel(
            id: "voice", displayName: "voice", provider: "offline", modalityOverride: .audioOutput)])
        let ordinaryVoice = makeStore([voice])
        _ = ordinaryVoice.replaceEntries(for: "trae", models: [])
        check("partial refresh retains voice template seeds", find(ordinaryVoice, "voice") != nil)
        let officialVoice = makeStore([voice])
        _ = officialVoice.replaceEntries(for: "trae", models: fresh, authority: .complete)
        check("complete refresh protects existing voice template seeds", find(officialVoice, "voice") == voice)
        VoiceProviderTemplate.mock = nil

        enum OfflineFailure: Error { case directoryFailed }
        for provider in [ProviderType.trae, .traeInternational] {
            var instance = ProviderInstance(id: "trae")
            instance.providerType = provider
            ModelsDevAPI.catalog = [model("wrong-public-id")]
            ModelsDevAPI.builtIn = [model("wrong-builtin-id")]
            ModelsDevAPI.calls = 0
            TraeAPI.usePicker = true
            do {
                let empty = try await ProviderConfigStore.fetchModelsWithFallback(instance, localEntryCount: previous.count)
                check("legal empty Trae fetch maps to Auto", empty.source == "api" && empty.authority == .complete
                      && empty.models.map(\.id) == [TraeAPI.defaultModel] && empty.vendorError == nil)
            } catch { check("legal empty Trae fetch must not throw", false) }
            TraeAPI.usePicker = false
            let failed = makeStore([entry("keep")], instance: instance)
            let before = failed.config.modelEntries
            ProviderConfigStore.fetched = .success(FetchedModelList(models: []))
            let unexpectedEmpty = await failed.refreshModels(for: instance)
            check("unvalidated empty Trae fetch never replaces the list", unexpectedEmpty.source == .kept
                  && failed.config.modelEntries == before && failed.saveCount == 0)
            check("empty never probes models.dev", ModelsDevAPI.calls == 0)
            ProviderConfigStore.fetched = .failure(OfflineFailure.directoryFailed)
            do {
                _ = try await ProviderConfigStore.fetchModelsWithFallback(instance, localEntryCount: 0)
                check("failed Trae fetch must throw, not fallback", false)
            } catch { check("failed Trae fetch throws original failure", error is OfflineFailure) }
            let keptOutcome = await failed.refreshModels(for: instance)
            check("failed Trae refresh keeps entries without save",
                  keptOutcome.source == .kept && failed.config.modelEntries == before && failed.saveCount == 0)
            check("failed Trae fetch never probes models.dev", ModelsDevAPI.calls == 0)
            ProviderConfigStore.fetched = .success(FetchedModelList(models: [model("api-official")]))
            let success = makeStore(previous + [hidden], instance: instance)
            let outcome = await success.refreshModels(for: instance)
            check("Trae API honors authority and hidden rows on each site",
                  outcome.source == .vendor && outcome.diff.removed == previous.count
                  && success.config.modelEntries.map(\.baseModel.id) == ["api-official", "hidden"])
        }
        var openAI = ProviderInstance(id: "trae")
        openAI.providerType = .openAI
        for complete in [true, false] {
            ProviderConfigStore.fetched = .success(FetchedModelList(models: [model("api-openai")], kind: .vendor(complete: complete)))
            let normalAPI = makeStore([entry("ordinary-old")], instance: openAI)
            let outcome = await normalAPI.refreshModels(for: openAI)
            check("ordinary API uses vendor completeness: \(complete)", outcome.source == .vendor
                  && outcome.listIncomplete == !complete && outcome.diff.removed == (complete ? 1 : 0)
                  && (find(normalAPI, "ordinary-old") == nil) == complete && find(normalAPI, "api-openai") != nil)
        }
        ProviderConfigStore.fetched = .success(FetchedModelList(models: []))
        let normalFallback = makeStore([entry("fallback-old")], instance: openAI)
        let fallbackOutcome = await normalFallback.refreshModels(for: openAI)
        check("existing local entries beat catalog fallback", fallbackOutcome.source == .kept && ModelsDevAPI.calls == 0
              && normalFallback.saveCount == 0 && find(normalFallback, "fallback-old") != nil)
        do {
            let result = try await ProviderConfigStore.fetchModelsWithFallback(openAI, localEntryCount: 0)
            check("ordinary empty instance permits non-destructive catalog fallback", result.source == "models.dev"
                  && result.authority == .partial && result.models.map(\.id) == ["wrong-public-id"] && ModelsDevAPI.calls == 1)
        } catch { check("ordinary catalog fallback should succeed", false) }
        print("\(checks) runtime checks; \(failures) failure(s)")
        exit(failures == 0 ? 0 : 1)
    }
}
