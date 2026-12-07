// Real production helpers/scorer are prepended verbatim by the Python runner.
// These are value/operation-count tests, NOT SwiftUI/Keychain/network benchmarks.
import Foundation

var failures = 0
func check(_ id: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS \(id)") }
    else { failures += 1; print("FAIL \(id)") }
}

// Standalone-only value models and inert dependencies for the exact extracted
// config observer/init + group projection. No persistence, Keychain or UI loop.
@propertyWrapper struct Published<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
enum FixtureProviderType: Equatable { case other, workBuddyChina, workBuddyAI }
struct ProviderInstance: Equatable {
    var id: String
    var label: String
    var providerType = FixtureProviderType.other
    var credentialType = "key"
    var isEnabled = true
    var traeCheckInConfiguration: String { id + credentialType }
}
struct ModelGroup: Equatable {
    var id: String
    var name: String
    var memberEntryIds: [String]
}
struct ProviderConfig: Equatable {
    var instances: [ProviderInstance]
    var modelEntries: [Entry]
    var modelGroups: [ModelGroup]
    static var empty: Self { Self(instances: [], modelEntries: [], modelGroups: []) }
}
enum NativeBalanceConfigurationGate {
    static func apply(previous: [ProviderInstance], current: [ProviderInstance]) {}
}
final class TraeCheckInConfigurationGate {
    static let shared = TraeCheckInConfigurationGate()
    func apply(previous: [String], current: [String], clear: (String) -> Void) {}
}
final class TraeCheckInStore {
    static let shared = TraeCheckInStore()
    func clear(_ id: String) {}
}
final class WorkBuddyOAuthCredentialGate {
    static let shared = WorkBuddyOAuthCredentialGate()
    func invalidate(instanceId: String) {}
}
enum FixtureGroupScope { case all, single(String?), none }
struct FixtureGroupConfig { var groupScope = FixtureGroupScope.all }
struct FixtureModel { var displayName: String }
struct Entry: Equatable {
    let id: String
    let name: String
    var model: FixtureModel { FixtureModel(displayName: name) }
}
struct Section { let label: String; let entries: [Entry] }
// Tencent Cloud screenshot scale: exactly 160 synthetic models, not a claim
// about the screenshot's contents, real providers, latency or measured FPS.
let models = (0..<160).map { Entry(id: "model-\($0)", name: "Model \($0)") }
let input = [Section(label: "Tencent Cloud", entries: models)]
var scores = 0
func project(_ query: String, _ sections: [Section] = input, limit: Int = 150) -> ModelPickerSearch.Result<Section> {
    ModelPickerSearch.project(sections, query: query, limit: limit,
        label: { $0.label }, entries: { $0.entries },
        replacing: { Section(label: $0.label, entries: $1) },
        providerScore: { ModelSearchScorer.score($0, query: $1) },
        entryScore: { entry, query in
            scores += 1
            return ModelSearchScorer.bestScore(of: [entry.name, entry.id], query: query)
        })
}
let all = project("")
check("search.160-input-no-cap-when-empty", all.sections[0].entries.count == 160 && all.totalMatches == 160)
scores = 0
let provider = project("tencent")
check("search.provider-label-skips-entry-scoring", scores == 0)
check("search.provider-match-cap-and-total", provider.totalMatches == 160 && provider.sections[0].entries.count == 150)
check("search.provider-preserves-order", provider.sections[0].entries.map(\.id) == Array(models.prefix(150)).map(\.id))
let none = project("zzzzzz")
check("search.filter-no-match", none.totalMatches == 0 && none.sections.isEmpty)
let ranked = project("model-1")
check("search.exact-ranks-first", ranked.sections.first?.entries.first?.id == "model-1")
let ties = [Section(label: "Other", entries: [Entry(id: "axb", name: "axb"), Entry(id: "ayb", name: "ayb")])]
check("search.stable-tie", project("ab", ties).sections[0].entries.map(\.id) == ["axb", "ayb"])
check("search.zero-limit-count", project("tencent", limit: 0).sections.isEmpty && project("tencent", limit: 0).totalMatches == 160)

// Inject signed scores: the real scorer returns no negative values, so its
// no-match examples alone cannot guard the helper's strict > 0 contract.
// Section entries arrive release-ranked, deliberately NOT alphabetic by ID.
let signedSections = [
    Section(label: "Release-ranked first", entries: [
        Entry(id: "low", name: "Low"), Entry(id: "negative", name: "Negative"),
        Entry(id: "z-newest", name: "Newest"), Entry(id: "zero", name: "Zero"),
        Entry(id: "a-older", name: "Older"), Entry(id: "high", name: "High")]),
    Section(label: "Release-ranked second", entries: [Entry(id: "highest", name: "Highest")])
]
let signedScores: [String: Int] = [
    "low": 1, "negative": -5, "z-newest": 40, "zero": 0,
    "a-older": 40, "high": 99, "highest": 999
]
var signedEntryCalls = 0
let signedProjection = ModelPickerSearch.project(signedSections, query: "signed", limit: 150,
    label: { $0.label }, entries: { $0.entries },
    replacing: { Section(label: $0.label, entries: $1) },
    providerScore: { label, _ in label == "Release-ranked first" ? 0 : -1 },
    entryScore: { entry, _ in
        signedEntryCalls += 1
        return signedScores[entry.id] ?? 0
    })
let signedIDs = signedProjection.sections.map { $0.entries.map(\.id) }
let signedFlatIDs = signedIDs.flatMap { $0 }
check("search.strict-positive-scores", signedProjection.totalMatches == 5 && signedEntryCalls == 7 && !signedFlatIDs.contains("zero") && !signedFlatIDs.contains("negative"))
check("search.descending-and-release-ranked-ties", signedIDs == [["high", "z-newest", "a-older", "low"], ["highest"]] && signedProjection.sections.map(\.label) == signedSections.map(\.label))

// Cross a section boundary, then exhaust the cap before the last section.
// Counting and scoring must continue after the 150th displayed row.
let capSections = [Section(label: "First", entries: Array(models.prefix(80))),
    Section(label: "Second", entries: Array(models.prefix(100))),
    Section(label: "Third", entries: Array(models.prefix(50)))]
scores = 0
let globalCap = project("model", capSections)
let globalCapIDs = globalCap.sections.map { $0.entries.map(\.id) }
let expectedCapIDs = [Array(models.prefix(80)).map(\.id), Array(models.prefix(70)).map(\.id)]
check("search.global-cap-and-full-total", globalCap.totalMatches == 230 && scores == 230 && globalCap.sections.map(\.label) == ["First", "Second"] && globalCapIDs == expectedCapIDs)

// Empty queries preserve all sections (even empty ones), ignore a zero limit,
// and invoke neither scoring callback.
let emptyQuerySections = capSections + [Section(label: "Empty", entries: [])]
var emptyQueryProviderCalls = 0
var emptyQueryEntryCalls = 0
let emptyQueryProjection = ModelPickerSearch.project(emptyQuerySections, query: "", limit: 0,
    label: { $0.label }, entries: { $0.entries },
    replacing: { Section(label: $0.label, entries: $1) },
    providerScore: { _, _ in emptyQueryProviderCalls += 1; return 1 },
    entryScore: { _, _ in emptyQueryEntryCalls += 1; return 1 })
let emptyQueryIDs = emptyQueryProjection.sections.map { $0.entries.map(\.id) }
let expectedEmptyQueryIDs = emptyQuerySections.map { $0.entries.map(\.id) }
check("search.empty-bypasses-scoring-and-limit", emptyQueryProjection.totalMatches == 230 && emptyQueryProviderCalls == 0 && emptyQueryEntryCalls == 0 && emptyQueryProjection.sections.map(\.label) == emptyQuerySections.map(\.label) && emptyQueryIDs == expectedEmptyQueryIDs)

var cache = ModelPickerProjectionCache<ModelPickerSearch.Result<Section>>()
var key = ModelPickerProjectionKey(generation: 1, query: "model", localeIdentifier: "en")
var builds = 0
scores = 0
for _ in 0..<500 {
    cache.update(key: key) { builds += 1; return project(key.query) }
}
check("cache.stream-500-build-once", builds == 1 && scores == 160)
key.query = "model-1"
cache.update(key: key) { builds += 1; return project(key.query) }
check("cache.query-invalidates", builds == 2)
key.generation += 1
cache.update(key: key) { builds += 1; return project(key.query) }
check("cache.generation-invalidates", builds == 3)
key.localeIdentifier = "zh-Hans"
cache.update(key: key) { builds += 1; return project(key.query) }
check("cache.locale-invalidates", builds == 4)

let sectionKey = ModelPickerSectionInput<String>(revision: 1, voiceRevision: 1,
    preferences: ["text"], existing: nil, filterRevision: nil, localeIdentifier: "en")
var changed = sectionKey
changed.revision += 1
check("input.config-invalidates", changed != sectionKey)
changed = sectionKey; changed.voiceRevision += 1
check("input.voice-invalidates", changed != sectionKey)
changed = sectionKey; changed.preferences = ["audio"]
check("input.modality-invalidates", changed != sectionKey)
changed = sectionKey; changed.existing = ["model-1"]
check("input.existing-invalidates", changed != sectionKey)
changed = sectionKey; changed.filterRevision = UUID()
check("input.filter-invalidates", changed != sectionKey)
changed = sectionKey; changed.localeIdentifier = "zh-Hans"
check("input.locale-invalidates", changed != sectionKey)
check("input.hash-matches-equality", Set([sectionKey, sectionKey, changed]).count == 2)

var sectionCache = ModelPickerSectionCache<String, [Section]>()
var sectionBuilds = 0
for _ in 0..<500 {
    // Fresh no-filter config UUIDs never enter the actual SectionInput key.
    let redrawKey = sectionKey
    if sectionCache.read(key: redrawKey) == nil {
        sectionBuilds += 1
        sectionCache.write(key: redrawKey, value: input)
    }
}
check("sections.stream-500-build-once", sectionBuilds == 1 && sectionCache.read(key: sectionKey)?.first?.entries.count == 160)
check("sections.locale-miss", sectionCache.read(key: changed) == nil)
changed = sectionKey; changed.filterRevision = UUID()
check("sections.filter-miss", sectionCache.read(key: changed) == nil)
changed = sectionKey; changed.revision += 1
sectionCache.write(key: changed, value: input)
check("sections.config-revokes-old", sectionCache.read(key: sectionKey) == nil && sectionCache.read(key: changed) != nil)

var probes = 0
let availability = ModelPickerCredentialProjection.resolve(Array(repeating: "provider-a", count: 160) + ["provider-b", "provider-b"]) {
    probes += 1; return $0 == "provider-a"
}
check("credential.deduplicated", probes == 2 && availability.count == 2)
check("credential.negative-result", availability["provider-b"] == false)
let captured = ModelPickerAvailabilityScope(generation: 1, revision: 2, authRevision: 3, credentialStamps: ["a": 4])
func accepts(_ current: ModelPickerAvailabilityScope, cancelled: Bool = false, active: Bool = true) -> Bool {
    ModelPickerAvailabilityFence.canPublish(captured: captured, current: current, cancelled: cancelled, active: active)
}
check("fence.current-publishes", accepts(captured))
var scope = captured; scope.generation += 1
check("fence.stale-generation", !accepts(scope))
scope = captured; scope.revision += 1
check("fence.stale-config", !accepts(scope))
scope = captured; scope.authRevision += 1
check("fence.stale-auth", !accepts(scope) && !captured.sameIdentity(as: scope))
scope = captured; scope.credentialStamps["a"] = 5
check("fence.stale-epoch", !accepts(scope) && !captured.sameIdentity(as: scope))
scope = captured; scope.credentialStamps = ["b": 4]
check("fence.account-switch", !accepts(scope))
check("fence.cancelled", !accepts(captured, cancelled: true))
check("fence.background", !accepts(captured, active: false))
check("ttl.missing", !ModelPickerAvailabilityFence.isFresh(publishedAt: nil, now: 10))
check("ttl.before-expiry", ModelPickerAvailabilityFence.isFresh(publishedAt: 10, now: 24.999))
check("ttl.exact-expiry", !ModelPickerAvailabilityFence.isFresh(publishedAt: 10, now: 25))
check("ttl.clock-rollback", !ModelPickerAvailabilityFence.isFresh(publishedAt: 10, now: 9))
check("session.same-real-id", ModelPickerSessionBoundary.canReuse("s", "s"))
check("session.nil-new-id", !ModelPickerSessionBoundary.canReuse(nil, "s"))
check("session.changed-id", !ModelPickerSessionBoundary.canReuse("s", "other"))
check("session.nil-callback-refresh", !ModelPickerSessionBoundary.canReuse(nil, nil))
// Real assignments through the verbatim production property observer, not
// key.revision += 1. Init and inbound assignment are also extracted verbatim.
// This is an offline integration harness, not the full store/sync/SwiftUI runtime.
let configA = ProviderConfig(instances: [ProviderInstance(id: "p", label: "Old provider")],
    modelEntries: [Entry(id: "a", name: "Alpha"), Entry(id: "b", name: "Beta")],
    modelGroups: [ModelGroup(id: "g", name: "Old group", memberEntryIds: ["a"])])
PickerConfigReplacementHarness.seed = configA
let configStore = PickerConfigReplacementHarness(fileURL: URL(fileURLWithPath: "/unused-picker-fixture"))
let groupPicker = PickerGroupProjectionHarness(store: configStore)
func liveSectionKey() -> ModelPickerSectionInput<String> {
    ModelPickerSectionInput(revision: configStore.configEpoch, voiceRevision: 0,
        preferences: nil, existing: nil, filterRevision: nil, localeIdentifier: "en")
}
func liveProbeScope() -> ModelPickerAvailabilityScope {
    // Hold generation/auth/stamps fixed: ONLY actual config replacement can
    // reject the old completion, even before an onChange starts a successor.
    ModelPickerAvailabilityScope(generation: 7, revision: configStore.configEpoch,
        authRevision: 3, credentialStamps: ["p": 9])
}
var replacementCache = ModelPickerSectionCache<String, [Section]>()
var replacementBuilds = 0
func readReplacementSections() -> [Section] {
    let key = liveSectionKey()
    if let hit = replacementCache.read(key: key) { return hit }
    replacementBuilds += 1
    let snapshot = configStore.config
    let value = [Section(label: snapshot.instances[0].label, entries: snapshot.modelEntries)]
    replacementCache.write(key: key, value: value)
    return value
}
check("replacement.init-seed-epoch-zero", configStore.configEpoch == 0 && configStore.configRevision == 0)
let firstConfigKey = liveSectionKey()
let firstProbe = liveProbeScope()
_ = readReplacementSections()
check("replacement.initial-group", groupPicker.read() == configA.modelGroups)
var renamed = configA
renamed.modelGroups[0].name = "Renamed group"
configStore.replaceFromSyncWithoutSave(renamed)
check("replacement.without-save-synchronous-epoch", configStore.configEpoch == 1 && configStore.configRevision == 0 && liveSectionKey() != firstConfigKey)
check("replacement.group-rename-same-id", groupPicker.read().first?.name == "Renamed group" && groupPicker.read().first?.id == "g")
groupPicker.debouncedSearch = "renamed"
check("replacement.group-search-new-name", groupPicker.read().count == 1)
groupPicker.debouncedSearch = "old group"
check("replacement.group-search-old-name-gone", groupPicker.read().isEmpty)
check("replacement.old-probe-before-successor-rejected", !ModelPickerAvailabilityFence.canPublish(captured: firstProbe, current: liveProbeScope(), cancelled: false, active: true) && !firstProbe.sameIdentity(as: liveProbeScope()))
let renamedProbe = liveProbeScope()
var membersB = renamed
membersB.modelGroups[0].memberEntryIds = ["b"]
configStore.replaceFromSyncWithoutSave(membersB)
groupPicker.config.groupScope = .single("g")
groupPicker.debouncedSearch = "beta"
check("replacement.group-members-a-to-b", groupPicker.read().first?.memberEntryIds == ["b"])
groupPicker.debouncedSearch = "alpha"
check("replacement.group-member-search-a-gone", groupPicker.read().isEmpty)
check("replacement.member-change-old-probe-rejected", !ModelPickerAvailabilityFence.canPublish(captured: renamedProbe, current: liveProbeScope(), cancelled: false, active: true))
let beforeMetadataKey = liveSectionKey()
let beforeMetadataProbe = liveProbeScope()
_ = readReplacementSections()
var metadata = membersB
metadata.instances[0].label = "New provider"
metadata.modelEntries[1] = Entry(id: "b", name: "Gamma metadata")
configStore.replaceFromSyncWithoutSave(metadata)
check("replacement.same-ids-metadata-cache-miss", replacementCache.read(key: liveSectionKey()) == nil && liveSectionKey() != beforeMetadataKey)
let newSections = readReplacementSections()
check("replacement.same-ids-new-label-and-model", newSections[0].label == "New provider" && newSections[0].entries[1].id == "b" && newSections[0].entries[1].name == "Gamma metadata")
check("replacement.metadata-search-new-name", project("gamma", newSections).totalMatches == 1 && project("beta", newSections).totalMatches == 0)
groupPicker.debouncedSearch = "gamma"
check("replacement.group-search-member-metadata", groupPicker.read().first?.id == "g")
check("replacement.metadata-old-probe-rejected", !ModelPickerAvailabilityFence.canPublish(captured: beforeMetadataProbe, current: liveProbeScope(), cancelled: false, active: true))
let currentProbe = liveProbeScope()
check("replacement.current-probe-publishes", ModelPickerAvailabilityFence.canPublish(captured: currentProbe, current: liveProbeScope(), cancelled: false, active: true))
var added = metadata
added.modelGroups.append(ModelGroup(id: "new", name: "New", memberEntryIds: ["a"]))
configStore.replaceFromSyncWithoutSave(added)
groupPicker.config.groupScope = .all
groupPicker.debouncedSearch = ""
check("replacement.group-add", groupPicker.read().map(\.id) == ["g", "new"])
var removed = added
removed.modelGroups.removeFirst()
configStore.replaceFromSyncWithoutSave(removed)
check("replacement.group-remove", groupPicker.read().map(\.id) == ["new"])
// Same picker inputs across distinct picker instances intentionally reuse a
// shared cache; a render/open itself must not generate a random config identity.
let buildsBeforeWarmOpen = replacementBuilds
_ = readReplacementSections()
let buildsAfterConfigApply = replacementBuilds
for _ in 0..<500 { _ = readReplacementSections() }
check("replacement.shared-cache-warm-picker-reuse", replacementBuilds == buildsAfterConfigApply && buildsAfterConfigApply == buildsBeforeWarmOpen + 1)
check("replacement.no-save-on-all-applies", configStore.configRevision == 0 && configStore.configEpoch == 5)

print("RESULT failures=\(failures)")
exit(failures == 0 ? 0 : 1)
