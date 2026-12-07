import SwiftUI
import UIKit
import AVFoundation

// [T-model-picker-performance] BEGIN pure helpers
// Kept in this registered source file; the standalone regression extracts this
// block verbatim (no SwiftUI, credentials, singleton stores or clock required).
struct ModelPickerSectionInput<Preference: Hashable>: Hashable {
    var revision: UInt
    var voiceRevision: Int
    var preferences: [Preference]?
    var existing: Set<String>?
    var filterRevision: UUID?
    var localeIdentifier: String
}

struct ModelPickerSectionCache<Preference: Hashable, Value> {
    private var revision: UInt?
    private var byKey: [ModelPickerSectionInput<Preference>: Value] = [:]

    func read(key: ModelPickerSectionInput<Preference>) -> Value? {
        guard revision == key.revision else { return nil }
        return byKey[key]
    }

    mutating func write(key: ModelPickerSectionInput<Preference>, value: Value) {
        if revision != key.revision || byKey.count >= 12 { byKey.removeAll() }
        revision = key.revision
        byKey[key] = value
    }
}

struct ModelPickerProjectionKey: Equatable {
    var generation: UInt
    var query: String
    var localeIdentifier: String
}

struct ModelPickerAvailabilityScope: Equatable, Sendable {
    var generation: UInt
    var revision: UInt
    var authRevision: UInt
    var credentialStamps: [String: UInt64]

    func sameIdentity(as other: Self) -> Bool {
        revision == other.revision && authRevision == other.authRevision
            && credentialStamps == other.credentialStamps
    }
}

enum ModelPickerAvailabilityFence {
    static let ttl: TimeInterval = 15

    static func isFresh(publishedAt: TimeInterval?, now: TimeInterval) -> Bool {
        guard let publishedAt else { return false }
        return now >= publishedAt && now - publishedAt < ttl
    }

    static func canPublish(captured: ModelPickerAvailabilityScope,
                           current: ModelPickerAvailabilityScope,
                           cancelled: Bool, active: Bool) -> Bool {
        !cancelled && active && captured == current
    }
}

enum ModelPickerSessionBoundary {
    static func canReuse(_ lhs: String?, _ rhs: String?) -> Bool {
        // A non-nil ID makes ensureSessionId unreachable. While nil, never
        // reuse an opaque callback: nil -> nil can carry a different creator.
        lhs != nil && lhs == rhs
    }
}

struct ModelPickerProjectionCache<Value> {
    private(set) var key: ModelPickerProjectionKey?
    private(set) var value: Value?

    @discardableResult
    mutating func update(key: ModelPickerProjectionKey, build: () -> Value) -> Bool {
        guard self.key != key else { return false }
        value = build()
        self.key = key
        return true
    }
}

enum ModelPickerSearch {
    struct Result<Section> {
        var sections: [Section]
        var totalMatches: Int
    }

    static func project<Section, Entry>(
        _ sections: [Section], query: String, limit: Int,
        label: (Section) -> String, entries: (Section) -> [Entry],
        replacing: (Section, [Entry]) -> Section,
        providerScore: (String, String) -> Int,
        entryScore: (Entry, String) -> Int
    ) -> Result<Section> {
        guard !query.isEmpty else {
            return Result(sections: sections, totalMatches: sections.reduce(0) { $0 + entries($1).count })
        }
        var result: [Section] = []
        var total = 0
        var remaining = max(0, limit)
        for section in sections {
            let source = entries(section)
            let matches: [Entry]
            if providerScore(label(section), query) > 0 {
                matches = source
            } else {
                // Source is already release-ranked. Preserve that order on equal
                // scores without recomputing release ranks inside a comparator.
                var scored: [(offset: Int, entry: Entry, score: Int)] = []
                scored.reserveCapacity(source.count)
                for (offset, entry) in source.enumerated() {
                    let score: Int = entryScore(entry, query)
                    if score > 0 {
                        scored.append((offset: offset, entry: entry, score: score))
                    }
                }
                scored.sort { lhs, rhs in
                    if lhs.score == rhs.score { return lhs.offset < rhs.offset }
                    return lhs.score > rhs.score
                }
                matches = scored.map { candidate in candidate.entry }
            }
            total += matches.count
            if remaining > 0 && !matches.isEmpty {
                let shown = Array(matches.prefix(remaining))
                result.append(replacing(section, shown))
                remaining -= shown.count
            }
        }
        return Result(sections: result, totalMatches: total)
    }
}

// Resolve expensive provider probes once per provider, not once per group member.
// The caller runs this on a utility task and fences publication against changes.
enum ModelPickerCredentialProjection {
    static func resolve<ID: Hashable>(_ ids: [ID], probe: (ID) -> Bool) -> [ID: Bool] {
        var result: [ID: Bool] = [:]
        for id in ids where result[id] == nil { result[id] = probe(id) }
        return result
    }
}
// [T-model-picker-performance] END pure helpers

private let pickerLog = AppLogger(category: "UnifiedPicker")

// MARK: - Virtual System Voice Entries

extension ModelEntry {
    /// System ASR — Online (server-based / cloud). Higher accuracy + more languages,
    /// but needs network, caps at 1 min / request and 1000 requests/hour per device,
    /// and uploads audio to Apple. `system-asr` (no suffix) kept as the legacy /
    /// default id so old selections still resolve.
    static let systemASROnline = ModelEntry(
        uuid: "system-asr-online",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr-online",
            displayName: AppLocalized("System Recognition (Online)", comment: "Built-in cloud ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    /// System ASR — Offline (on-device). Fully offline, no time/rate limits, audio
    /// stays on device, and the recognition-language switch actually matters
    /// (on-device is monolingual per locale). Falls back to Online when the chosen
    /// language has no on-device model.
    static let systemASROffline = ModelEntry(
        uuid: "system-asr-offline",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr-offline",
            displayName: AppLocalized("System Recognition (Offline)", comment: "Built-in on-device ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    /// Legacy/default ASR entry (maps to Offline-preferred behavior). Retained so
    /// existing "…/system-asr" references and the bare sentinel keep resolving.
    static let systemASR = ModelEntry(
        uuid: "system-asr",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr",
            displayName: AppLocalized("System Speech Recognition", comment: "Built-in ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    static let systemTTS = ModelEntry(
        uuid: "system-tts",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-tts",
            displayName: AppLocalized("System Voice (Auto)", comment: "Built-in TTS auto-by-language option"),
            provider: "system",
            modalityOverride: [.audioOutput]
        ),
        isHidden: true
    )

    /// One selectable ModelEntry per filtered Apple TTS voice (Stage 1). The
    /// entry id is the composite "<sentinel>/<voice.identifier>" so selection is
    /// preserved through VoiceSelectionStore and resolved back to a concrete
    /// AVSpeechSynthesisVoice at synthesis time. The always-present "System Voice
    /// (Auto)" default (`.systemTTS`) leads the list for by-language auto-select.
    @MainActor
    static func systemTTSVoiceEntries() -> [ModelEntry] {
        // providerInstanceId = the bare sentinel keeps isSystemEntry(...) true;
        // model.id = the voice identifier makes ModelEntry.id (= "{provider}/{model.id}")
        // the composite "<sentinel>/<voice.identifier>" the resolver reads back.
        SystemVoiceCatalog.ttsModels().map { model in
            ModelEntry(
                providerInstanceId: SystemVoiceProvider.builtinProviderId,
                model: model,
                isHidden: true
            )
        }
    }
}

// MARK: - ModelPickerConfig

struct ModelPickerConfig {
    /// Nil filters ignore this UUID entirely, including stream-like parent
    /// reconstruction. Custom filter callers may pass a stable explicit revision
    /// only while captures/semantics are unchanged; fresh closures default to
    /// isolated caches rather than guessing equivalence. There are currently no
    /// custom-filter callers. Assigning a new filter to a copied config revokes it.
    var candidateFilterRevision = UUID()
    var title: LocalizedStringKey = "Select Model"
    var mode: Mode = .single

    var explicitPreferModality: [ModelModality]?

    var groupScope: GroupScope = .all

    var candidateFilter: ((ModelEntry) -> Bool)? {
        didSet { candidateFilterRevision = UUID() }
    }
    var isDisabled: ((ModelEntry) -> Bool)?
    var existingIds: (@MainActor () -> Set<String>)?
    var headerNote: String?
    var showGroups: Bool = true
    var showCreateGroup: Bool = false
    var createGroupDirection: VoiceDirection?
    var dismissOnSelect: Bool = true

    var currentEntryId: (@MainActor () -> String?)?
    var currentGroupId: (@MainActor () -> String?)?
    /// Real session id, used for background latency speed-tests (OpenCode models
    /// need a session or the request fails). Passed through from the owning view.
    var currentSessionId: (@MainActor () -> String?)?

    var onSelect: (@MainActor (ModelEntry) -> Void)?
    var onSelectGroup: (@MainActor (ModelGroup) -> Void)?
    /// Tap on a member row inside an expanded group. Receives the parent group so
    /// the caller can keep the group binding (pin the entry within the group's
    /// strategy) instead of downgrading to a direct-entry binding. Falls back to
    /// `onSelect` when nil.
    var onSelectInGroup: (@MainActor (ModelEntry, ModelGroup) -> Void)?
    var onAddMulti: (@MainActor (Set<String>) -> Void)?

    enum Mode { case single, multi }
    enum GroupScope: Equatable {
        case all
        case single(String?)
        case none
    }

    @MainActor
    var effectivePreferModality: [ModelModality]? {
        if let explicit = explicitPreferModality { return explicit }
        guard case .single(let groupId) = groupScope, let gid = groupId else { return nil }
        let store = ProviderConfigStore.shared
        if gid == store.voiceInputGroupId  { return [.audioInput] }
        if gid == store.voiceOutputGroupId { return [.audioOutput] }
        // [T-ios-vision-group #182] Adding models to the Vision Group surfaces
        // image-capable models first — a text-only member there would be dead
        // weight the resolver silently filters out.
        if gid == store.visionGroupId      { return [.imageInput] }
        return nil
    }

    // MARK: - Factory Methods

    /// Whether `model` can serve the voice direction: dedicated voice model OR
    /// multimodal with the required audio modality (chat-based transcription).
    /// A catalog-tagged OpenRouter model is judged by its voice role
    /// ([T-openrouter-voice-catalog]); everything else keeps the audio-bit rule.
    private static func canServe(_ model: LLMModel, direction: VoiceDirection) -> Bool {
        direction == .input ? model.isVoiceInputCandidate : model.isVoiceOutputCandidate
    }

    @MainActor
    static func voiceInput() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        let selection = VoiceSelectionStore.shared
        return ModelPickerConfig(
            title: "Voice Input",
            mode: .single,
            explicitPreferModality: [.audioInput],
            groupScope: .single(store.voiceInputGroupId),
            isDisabled: { !canServe($0.model, direction: .input) },
            showCreateGroup: true,
            createGroupDirection: .input,
            // Effective selection mirrors VoiceProviderResolver: explicit override
            // first; with no override the configured group is the selection; with
            // neither, the offline System engine is the effective default.
            currentEntryId: {
                if let sel = selection.inputEntryId { return sel }
                return store.voiceInputGroupId == nil ? VoiceProviderResolver.systemEntryId : nil
            },
            currentGroupId: {
                selection.inputEntryId == nil ? store.voiceInputGroupId : nil
            },
            onSelect: { entry in
                if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                    // Preserve the Online/Offline composite id (entry.id =
                    // "<sentinel>/system-asr-online|offline") so the choice survives;
                    // the bare/legacy System entry collapses to the sentinel.
                    let eid = entry.id
                    selection.inputEntryId = (eid.hasSuffix("/system-asr-online")
                        || eid.hasSuffix("/system-asr-offline")) ? eid : VoiceProviderResolver.systemEntryId
                } else {
                    selection.inputEntryId = entry.id
                }
            },
            onSelectGroup: { group in
                let entries = group.memberEntryIds.compactMap { store.entry(for: $0) }
                if let e = entries.first(where: { canServe($0.model, direction: .input) }) ?? entries.first {
                    selection.inputEntryId = e.id
                }
            }
        )
    }

    @MainActor
    static func voiceOutput() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        let selection = VoiceSelectionStore.shared
        return ModelPickerConfig(
            title: "Voice Output",
            mode: .single,
            explicitPreferModality: [.audioOutput],
            groupScope: .single(store.voiceOutputGroupId),
            isDisabled: { !canServe($0.model, direction: .output) },
            showCreateGroup: true,
            createGroupDirection: .output,
            currentEntryId: {
                if let sel = selection.outputEntryId { return sel }
                return store.voiceOutputGroupId == nil ? VoiceProviderResolver.systemEntryId : nil
            },
            currentGroupId: {
                selection.outputEntryId == nil ? store.voiceOutputGroupId : nil
            },
            onSelect: { entry in
                if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                    // A specific System voice (composite id "<sentinel>/<voiceId>")
                    // is preserved so synthesis uses that exact AVSpeechSynthesisVoice;
                    // the bare "System Voice (auto)" default collapses to the sentinel.
                    selection.outputEntryId = VoiceProviderResolver.selectedSystemVoiceId(entry.id) != nil
                        ? entry.id
                        : VoiceProviderResolver.systemEntryId
                } else {
                    selection.outputEntryId = entry.id
                }
                VoiceOutputPlayer.shared.resetActiveModel()
            },
            onSelectGroup: { group in
                let entries = group.memberEntryIds.compactMap { store.entry(for: $0) }
                if let e = entries.first(where: { canServe($0.model, direction: .output) }) ?? entries.first {
                    selection.outputEntryId = e.id
                }
                VoiceOutputPlayer.shared.resetActiveModel()
            }
        )
    }

    @MainActor
    static func agentLoopAddModels() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        return ModelPickerConfig(
            mode: .multi,
            groupScope: .none,
            existingIds: {
                let entries = Set(store.agentLoopModelEntryIds)
                let groupEntryIds = Set(store.agentLoopGroupIds.compactMap { store.group(for: $0) }.flatMap(\.memberEntryIds))
                return entries.union(groupEntryIds)
            },
            onAddMulti: { ids in for id in ids.sorted() { store.addAgentLoopEntry(id) } }
        )
    }
}

// MARK: - UnifiedModelPicker

@MainActor
struct UnifiedModelPicker: View {
    let config: ModelPickerConfig
    @ObservedObject private var store = ProviderConfigStore.shared
    /// Observed so the System voice rows rebuild when the available-voices roster
    /// changes (Enhanced/Premium pack download, Personal Voice creation).
    @ObservedObject private var systemVoiceRoster = SystemVoiceRoster.shared
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    /// [T-picker-search-debounce] The query the LIST actually filters on (GH#271).
    ///
    /// `searchText` follows the keyboard; this trails it by `searchDebounce`.
    /// Binding the filter straight to `searchText` meant every keystroke ran the
    /// whole filter+sort pass synchronously during view evaluation — at 7,000+
    /// models that is a visible freeze per character. Debouncing collapses a
    /// burst of typing into ONE pass.
    @State private var debouncedSearch = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var selectedEntryIds: Set<String> = []
    @State private var expandedGroupIds: Set<String> = []
    @State private var collapsedInstanceIds: Set<String> = []
    @State private var collapseSeeded = false
    @State private var showCreateGroupSheet = false
    /// Presents the full Model Groups management page (Settings → Model Groups)
    /// on top of the picker via the "Edit" affordance in the group section header,
    /// so users can reconfigure groups without dismissing the picker and digging
    /// through Settings.
    @State private var showGroupsManager = false
    /// The model row whose Quick Test sheet is open (nil = none). Set by the
    /// per-row bolt button so any model — cloud, group member, or System voice —
    /// can be smoke-tested (speak / text output) without leaving the picker.
    @State private var quickTestEntry: ModelEntry?
    /// [T-picker-provider-edit] The provider whose detail page is open from its
    /// section header's edit button (nil = none).
    @State private var editingProvider: ProviderEditTarget?
    /// [T-quota-badge-ui] The provider whose quota detail sheet is open from its
    /// header pill. Hosted here like `editingProvider`, not on the header.
    @State private var quotaDetailProvider: ProviderEditTarget?
    private struct DiagnosticsFile: Identifiable {
        let id = UUID()
        let url: URL
    }
    @State private var diagnosticsFile: DiagnosticsFile?

    private func exportSpeedTestDiagnostics() {
        let snapshot = ModelLatencyDiagnostics.shared.snapshot()
        Task { @MainActor in
            let url = await Task.detached(priority: .utility) { () -> URL? in
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("speedtest-diagnostics-\(UUID().uuidString).json")
                do {
                    try ModelLatencyDiagnostics.encode(snapshot).write(to: url, atomically: true, encoding: .utf8)
                    return url
                } catch { return nil }
            }.value
            if let url { diagnosticsFile = DiagnosticsFile(url: url) }
            else { MinisToast.show(String(localized: "Could not export speed-test diagnostics", table: "SpeedTest")) }
        }
    }

    // The export menu is a clear window overlay, not a native context menu.
    // Speed-test state is owned by ChatOptimizer for the process lifetime.
    // Only leaf views observe it: rebuilding this picker cannot disconnect a
    // callback from its badge object or reset the toolbar's in-flight state.

    /// [T-picker-provider-edit] Identifiable wrapper so `.sheet(item:)` can drive
    /// the provider detail page.
    struct ProviderEditTarget: Identifiable, Equatable { let id: String }

    /// [T-picker-provider-edit] The instance a section header's edit button may
    /// open, or nil when there is none: only a provider saved in the store has a
    /// detail page. The built-in System voice section is a synthetic, local-only
    /// instance (never stored) - `instance(for:)` resolves it, but there is
    /// nothing to edit, so it is excluded explicitly as well as by the lookup.
    static func providerEditTarget(forSectionInstanceId id: String,
                                   storedInstanceIds: [String]) -> ProviderEditTarget? {
        guard !id.isEmpty,
              id != SystemVoiceProvider.builtinProviderId,
              !id.hasPrefix(SystemVoiceProvider.builtinProviderId + "/"),
              storedInstanceIds.contains(id) else { return nil }
        return ProviderEditTarget(id: id)
    }

    // [T-picker-cache-first] Pool inputs are value snapshots, not render-time work.
    @State private var sections: [InstanceSection]?
    @State private var sectionsInput: SectionInput?
    @State private var refreshTask: Task<Void, Never>?
    @State private var sectionsGeneration: UInt = 0
    @State private var searchProjection = ModelPickerProjectionCache<ModelPickerSearch.Result<InstanceSection>>()
    @State private var storedInstanceIds: [String] = []
    @State private var speedTestableInstanceIds: Set<String> = []
    @State private var memberReasons: [String: String] = [:]
    @State private var availableMemberCounts: [String: Int] = [:]
    @State private var visibleGroups: [ModelGroup] = []
    @State private var credentialAvailability: [String: Bool] = [:]
    @State private var availabilityTask: Task<Void, Never>?
    @State private var availabilityGeneration: UInt = 0
    @State private var publishedAvailabilityScope: ModelPickerAvailabilityScope?
    @State private var availabilityPublishedAt: TimeInterval?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale

    typealias InstanceSection = (instance: ProviderInstance, entries: [ModelEntry])
    private typealias SectionInput = ModelPickerSectionInput<ModelModality>

    private var sectionInput: SectionInput {
        SectionInput(revision: store.configEpoch, voiceRevision: systemVoiceRoster.revision,
                     preferences: config.effectivePreferModality, existing: config.existingIds?(),
                     filterRevision: config.candidateFilter == nil ? nil : config.candidateFilterRevision,
                     localeIdentifier: locale.identifier + "|" + AppBundle.current.bundlePath)
    }

    @MainActor
    private enum SectionCache {
        // All picker identities read the same MainActor singleton store. Its
        // replacement epoch is shared too: warm opens reuse, sync never does.
        static var storage = ModelPickerSectionCache<ModelModality, [InstanceSection]>()

        static func read(key: SectionInput) -> [InstanceSection]? {
            storage.read(key: key)
        }

        static func write(key: SectionInput, value: [InstanceSection]) {
            storage.write(key: key, value: value)
        }
    }

    private var isMulti: Bool { config.mode == .multi }

    // MARK: - Candidate Filtering

    private func matchesPreference(_ modality: ModelModality, prefs: [ModelModality]) -> Bool {
        prefs.contains { modality.isSuperset(of: $0) }
    }

    private func candidateEntries(snapshot: ProviderConfig, input: SectionInput) -> [ModelEntry] {
        let prefs = input.preferences
        let enabledIds = Set(snapshot.instances.lazy.filter(\.isEnabled).map(\.id))
        // No store.modelEntries getter: it performs a whole-table alphabetic
        // sort which would immediately be discarded by release-ranking below.
        var pool = snapshot.modelEntries.filter { entry in
            guard !entry.isHidden else { return false }
            guard enabledIds.contains(entry.providerInstanceId) else { return false }
            guard let prefs, !prefs.isEmpty else { return true }
            return matchesPreference(entry.model.capabilities.supportedModalities, prefs: prefs)
        }
        if let prefs, !prefs.isEmpty {
            if prefs.contains(where: { $0 == .audioInput }) {
                // Two selectable System ASR models: Online (cloud) leads — higher
                // accuracy + more languages — then Offline (on-device) for
                // privacy/offline. The user picks the trade-off explicitly.
                pool.append(.systemASROnline)
                pool.append(.systemASROffline)
            }
            if prefs.contains(where: { $0 == .audioOutput }) {
                // "System Voice (Auto)" default first, then one row per installed
                // Apple voice (Stage 1). `systemVoiceRoster` is observed so the
                // list rebuilds when the user downloads/removes voice packs.
                pool.append(.systemTTS)
                pool.append(contentsOf: ModelEntry.systemTTSVoiceEntries())
            }
        }
        if let f = config.candidateFilter { pool = pool.filter(f) }
        if let existing = input.existing { pool = pool.filter { !existing.contains($0.id) } }
        return pool
    }

    /// [T-picker-cache-first] Build once per pool-input change. The config's raw
    /// entries are filtered once, then release-ranked per provider; no discarded
    /// alphabetic whole-table sort or per-entry provider scan precedes that work.
    private func buildSections(snapshot: ProviderConfig, input: SectionInput) -> [InstanceSection] {
        let candidates = candidateEntries(snapshot: snapshot, input: input)
        let systemEntries = candidates.filter { VoiceProviderResolver.isSystemEntry($0.providerInstanceId) }
        let regularEntries = candidates.filter { !VoiceProviderResolver.isSystemEntry($0.providerInstanceId) }
        var result: [(ProviderInstance, [ModelEntry])] = []
        // Built-in System engine FIRST — as its own provider section (Phase C), the
        // same collapsible header treatment as any cloud provider, driven by the
        // synthetic local-only instance rather than a parallel systemSection.
        if !systemEntries.isEmpty {
            result.append((SystemVoiceProvider.providerInstance, systemEntries))
        }
        let grouped = Dictionary(grouping: regularEntries, by: { $0.providerInstanceId })
        var seen = Set<String>()
        // [T-ios-model-picker-provider-order] Walk providerType-major, exactly
        // like ProviderInstancesView's section list, then `store.instances`
        // order WITHIN each type.
        //
        // Both screens already read the same `store.instances` array in the
        // same order — the bug was never a different sort key. The management
        // page renders `ForEach(ProviderType.allCases) { type in
        // store.instances.filter { $0.providerType == type } }`, i.e. it is
        // grouped by protocol ("OpenAI", "Responses API (v3)", …), so the
        // global array's type-interleaving is invisible there. This picker
        // walked the same array FLAT, which exposed that interleaving and made
        // the two orders disagree (user report: management shows
        // RelayA → RelayA-Image → RelayA-Grok …, picker shows DeepSeek → RelayA → Codex CPA
        // → RelayA-Image …).
        //
        // Reordering cannot fix this from the data side: `moveInstances`
        // deliberately permutes only WITHIN a type section and pins every other
        // instance to its existing global slot, so an OpenAI provider can never
        // be dragged past a Responses-API one. Type-major iteration here is
        // what makes the picker reproduce what the user actually arranged.
        for type in ProviderType.allCases {
            for instance in snapshot.instances
            where instance.isEnabled && instance.providerType == type {
                guard !seen.contains(instance.id) else { continue }
                seen.insert(instance.id)
                if let entries = grouped[instance.id], !entries.isEmpty {
                    // [T-model-release-ranking] Order models WITHIN the section
                    // newest-first. This is a different axis from the provider
                    // ordering above and must not be confused with it: provider
                    // sections follow the user's arrangement, models inside a
                    // section follow release date.
                    //
                    // The raw snapshot deliberately skips alphabetic sorting;
                    // apply the decorated release-rank sort once per section.
                    result.append((instance, ProviderConfigStore.sortedByReleaseRank(entries)))
                }
            }
        }
        return result
    }

    // MARK: - Search

    /// [T-picker-search-debounce] How long typing must settle before the list
    /// re-filters. 120ms sits inside the 100-150ms the issue suggests: long
    /// enough that a burst of typing is one pass, short enough to feel
    /// immediate.
    private static let searchDebounce: Duration = .milliseconds(120)

    /// [T-picker-search-cap] Rows rendered for one search.
    ///
    /// A two-letter query against an aggregator can match thousands of models,
    /// and mounting that many rows at once stalls the main thread no matter how
    /// fast the filter is. The cap bounds the WORK, and the footer says the
    /// result was truncated so it never silently looks like "that's all".
    private static let maxSearchResults = 150

    /// Match + rank in one pass. 0 = no match.
    ///
    /// [T-picker-search-relevance] Replaces the old Bool `fuzzyMatch` (GH#272):
    /// filtering alone left results in the provider's default order, so a loose
    /// subsequence hit could outrank an exact one.
    private func matchScore(_ text: String, query: String) -> Int {
        ModelSearchScorer.score(text, query: query)
    }

    /// [T-model-picker-performance] Event-driven projection. No score/filter/sort
    /// runs in body, collapse/selection handlers, quota ticks or latency leaves.
    private func updateSearchProjection() {
        visibleGroups = buildVisibleGroups()
        let query = debouncedSearch.lowercased()
        let base = sections ?? []
        searchProjection.update(key: ModelPickerProjectionKey(generation: sectionsGeneration, query: query,
                                                               localeIdentifier: sectionInput.localeIdentifier)) {
            ModelPickerSearch.project(base, query: query, limit: Self.maxSearchResults,
                label: { $0.instance.label }, entries: { $0.entries },
                replacing: { ($0.instance, $1) },
                providerScore: { ModelSearchScorer.score($0, query: $1) },
                entryScore: { entry, query in
                    ModelSearchScorer.bestScore(of: [entry.model.displayName, entry.model.id], query: query)
                })
        }
        speedTestableInstanceIds = Set(cappedEntriesByInstance.compactMap { section in
            section.entries.contains { $0.model.capabilities.supportedModalities.contains(.textOutput) }
                ? section.instance.id : nil
        })
    }

    private var cappedEntriesByInstance: [InstanceSection] {
        searchProjection.value?.sections ?? []
    }

    private var totalSearchMatches: Int {
        searchProjection.value?.totalMatches ?? 0
    }

    // MARK: - Groups

    private func buildVisibleGroups() -> [ModelGroup] {
        switch config.groupScope {
        case .all:
            let groups = store.modelGroups
            let query = debouncedSearch.lowercased()
            guard !query.isEmpty else { return groups }
            return groups.filter { matchScore($0.name, query: query) > 0 }
        case .single(let groupId):
            guard let gid = groupId, let g = store.group(for: gid) else { return [] }
            let query = debouncedSearch.lowercased()
            guard !query.isEmpty else { return [g] }
            if matchScore(g.name, query: query) > 0 { return [g] }
            let memberMatch = g.memberEntryIds.contains { id in
                store.entry(for: id).map { matchScore($0.model.displayName, query: query) > 0 } ?? false
            }
            return memberMatch ? [g] : []
        case .none:
            return []
        }
    }

    // MARK: - Body

    var body: some View {
        // Only badge and toolbar leaves observe ChatOptimizer's stable state.
        // The list itself never subscribes or decodes a disk cache on a tick.
        List {
            if let note = config.headerNote {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // System now renders through the generic instanceSection loop below
            // (its synthetic instance leads entriesByInstance) — no parallel section.

            if config.showGroups && !visibleGroups.isEmpty {
                Section {
                    ForEach(visibleGroups) { group in
                        groupRow(group)
                        if expandedGroupIds.contains(group.id) {
                            groupMemberRows(group)
                        }
                    }
                } header: {
                    HStack {
                        Text("Model Groups")
                        Spacer()
                        Button {
                            showGroupsManager = true
                        } label: {
                            Text("Edit")
                                .font(.caption)
                                .textCase(nil)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                    }
                } footer: {
                    if searchText.isEmpty {
                        switch config.groupScope {
                        case .all:
                            Text("Bind this session to a group for automatic fallback or load balancing.")
                        case .single:
                            Text("Pick a group whose audio-capable models drive this direction.")
                        case .none:
                            EmptyView()
                        }
                    }
                }
            }

            // [T-picker-search-cap] Render the capped list; the footer below
            // says so when matches were truncated.
            ForEach(cappedEntriesByInstance, id: \.instance.id) { item in
                instanceSection(item)
            }
            if !debouncedSearch.isEmpty, totalSearchMatches > Self.maxSearchResults {
                Section {
                    // Format string, not interpolation into the key: an
                    // interpolated key would bake runtime numbers into the
                    // catalog lookup and never resolve.
                    Text(String(format: AppLocalized("Showing the %d best matches of %d. Type more to narrow the search."),
                                Self.maxSearchResults, totalSearchMatches))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }

            // [T-picker-cache-first] Cold path only: no cache yet, first build
            // still running. A warm open never shows this.
            if sections == nil {
                Section {
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            ProgressView()
                            Text("Loading models...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }
            } else if visibleGroups.isEmpty && cappedEntriesByInstance.isEmpty {
                emptySection
            }

            if config.showCreateGroup {
                Section {
                    Button {
                        showCreateGroupSheet = true
                    } label: {
                        Label("Create group from models…", systemImage: "plus.rectangle.on.folder")
                            .font(.subheadline)
                    }
                }
            }
        }
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search models")
        // [T-picker-search-debounce] Drive the debounced query (GH#271).
        //
        // Each keystroke cancels the pending task, so a burst of typing runs the
        // filter+sort ONCE instead of once per character. Clearing is applied
        // immediately — waiting 120ms to restore the full list after the user
        // empties the field reads as lag, and restoring it costs nothing since
        // the unsearched path just returns the cached sections.
        .onChange(of: searchText) { newValue in
            searchDebounceTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                debouncedSearch = ""
                return
            }
            searchDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: Self.searchDebounce)
                guard !Task.isCancelled else { return }
                debouncedSearch = trimmed
            }
        }
        .onChange(of: debouncedSearch) { _ in updateSearchProjection() }
        .onChange(of: config.groupScope) { _ in visibleGroups = buildVisibleGroups() }
        .onDisappear { searchDebounceTask?.cancel() }
        .navigationTitle(config.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            ModelLatencyDiagnostics.shared.record("picker-appear", source: isMulti ? "multi" : "single")
            // [T-picker-cache-first] Cache read is synchronous, so a warm open
            // already has its rows on this first frame; the rebuild is deferred.
            loadSections()
            refreshMemberAvailability()
            seedCollapse()
            SystemVoiceCatalog.startObservingVoiceChanges()
            // Leaves read the live in-memory snapshot, including when this
            // picker appears halfway through a run. No disk snapshot adoption.
            let sid = config.currentSessionId?()
            Task { await ChatOptimizer.shared.ensureLatencyDataOnce(sessionId: sid) }
        }
        .onDisappear {
            refreshTask?.cancel()
            availabilityTask?.cancel()
        }
        .onChange(of: sections == nil) { _ in seedCollapse() }
        .onChange(of: sectionInput) { _ in
            loadSections()
            refreshMemberAvailability()
        }
        .onChange(of: store.authRevision) { _ in refreshMemberAvailability() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            // Backstop for credential changes that missed a notification. This
            // task is scoped to the visible, foreground picker, not each row.
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 15_000_000_000) }
                catch { return }
                guard !Task.isCancelled, scenePhase == .active else { return }
                refreshMemberAvailability()
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { refreshMemberAvailability() }
            else { availabilityTask?.cancel() }
        }
        .toolbar { toolbarContent }
        .sheet(isPresented: $showCreateGroupSheet) {
            NavigationStack {
                UnifiedModelPicker(config: createGroupConfig())
            }
        }
        .sheet(isPresented: $showGroupsManager) {
            NavigationStack {
                ModelGroupsView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showGroupsManager = false }
                        }
                    }
            }
        }
        .sheet(item: $editingProvider) { target in
            // [T-picker-provider-edit] The provider's own detail page, on top of
            // the picker (same pattern as the Model Groups "Edit" sheet), so the
            // user returns to the picker with their place kept. Edits land in the
            // store and the picker rebuilds from `configEpoch`.
            NavigationStack {
                ProviderInstanceDetailView(instanceId: target.id)
                    .toolbar {
                        // Leading: the detail page's own action owns the trailing slot.
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { editingProvider = nil }
                        }
                    }
            }
        }
        .sheet(item: $quotaDetailProvider) { target in
            // [T-quota-badge-ui] Read-only quota details, on top of the picker.
            QuotaDetailSheet(instanceId: target.id)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $diagnosticsFile) { file in
            MinisShareSheet(url: file.url)
        }
        .sheet(item: $quickTestEntry) { entry in
            // [T-quicktest-stale-session] .id(entry.id) forces a FRESH view
            // identity per model: @StateObject's initial-value closure only
            // evaluates when the identity is first established, and an
            // interactive swipe-dismiss followed by opening another model's
            // test could reuse the previous identity — header showed the new
            // model while TestSession still ran the OLD one.
            ModelQuickTestSheet(entry: entry)
                .id(entry.id)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    /// Green "Active" capsule for the model a group is currently using. Sits
    /// inline after the model name rather than at the row's trailing edge,
    /// where it took width from the "Provider · model-id" line and made long
    /// ids wrap. `fixedSize` keeps the capsule whole, so a long name wraps
    /// beside it exactly as it did before rather than squeezing it.
    private var activeBadge: some View {
        Text("Active")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.green)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.green.opacity(0.1))
            .clipShape(Capsule())
            .fixedSize()
    }

    /// Compact per-row Quick Test button — opens the SAME ModelQuickTestSheet used
    /// by the provider model list, for a consistent experience everywhere (the
    /// sheet auto-plays audio results, so a voice test speaks on its own). Reused
    /// across cloud rows, group members, and System voices.
    private func quickTestButton(_ entry: ModelEntry) -> some View {
        Button {
            quickTestEntry = entry
        } label: {
            Image(systemName: "bolt.badge.checkmark")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .frame(width: 32, height: 32) // keep the control column even if its label changes
        .accessibilityLabel(Text("Quick Test \(entry.model.displayName)"))
    }

    /// Nested multi-select picker for "Create group from models…". The voice
    /// direction is carried via `explicitPreferModality` (no group exists yet,
    /// so scope inference can't apply) — the System virtual entry unlocks
    /// automatically for the matching direction.
    @MainActor
    private func createGroupConfig() -> ModelPickerConfig {
        let dir = config.createGroupDirection
        let parentConfig = config
        let dismissPicker = dismiss
        return ModelPickerConfig(
            title: "Create Group",
            mode: .multi,
            explicitPreferModality: dir.map { $0 == .input ? [.audioInput] : [.audioOutput] },
            groupScope: .none,
            headerNote: dir?.filterNote,
            onAddMulti: { ids in
                guard !ids.isEmpty else { return }
                let store = ProviderConfigStore.shared
                let name = Self.uniqueGroupName(for: dir, store: store)
                let group = ModelGroup(name: name, memberEntryIds: ids.sorted())
                store.addGroup(group)
                if let dir {
                    if dir == .input { store.voiceInputGroupId = group.id }
                    else { store.voiceOutputGroupId = group.id }
                }
                if let firstId = ids.sorted().first {
                    if let entry = store.entry(for: firstId) {
                        parentConfig.onSelect?(entry)
                    } else if VoiceProviderResolver.isSystemEntry(firstId) {
                        parentConfig.onSelect?(dir == .output ? .systemTTS : .systemASR)
                    }
                }
                dismissPicker()
            }
        )
    }

    private static func uniqueGroupName(for dir: VoiceDirection?, store: ProviderConfigStore) -> String {
        let base: String
        switch dir {
        case .input:  base = AppLocalized("Voice Input", comment: "Default voice input group name")
        case .output: base = AppLocalized("Voice Output", comment: "Default voice output group name")
        case nil:     base = AppLocalized("New Group", comment: "Default group name")
        }
        let existing = Set(store.modelGroups.map(\.name))
        if !existing.contains(base) { return base }
        var n = 2
        while existing.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if isMulti {
            ToolbarItem(placement: .topBarLeading) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add (\(selectedEntryIds.count))") {
                    config.onAddMulti?(selectedEntryIds)
                    dismiss()
                }
                .font(.body.weight(.semibold))
                .disabled(selectedEntryIds.isEmpty)
            }
        } else {
            // [T-quick-speedtest] Manual "speed test all models" button (top-left).
            // Tests EVERY model of EVERY account (not just the ones the agent
            // would auto-pick), and retries models that failed before.
            ToolbarItem(placement: .topBarLeading) {
                // Only the toolbar leaf subscribes to shared run status.
                SpeedTestButton(export: exportSpeedTestDiagnostics) {
                    Task { @MainActor in
                        await ChatOptimizer.shared.speedTestAll(
                            sessionId: config.currentSessionId?(),
                            includeAllAccounts: true
                        )
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { dismiss() }
            }
        }
    }

    /// A stable "which System row" key from an entry/selection id: the specific
    /// voice id, the ASR online/offline variant, or "" for the bare sentinel / auto
    /// default. Lets exactly ONE System row show selected in the generic entryRow.
    private static func systemRowKey(_ id: String?) -> String {
        guard let id else { return "" }
        if let v = VoiceProviderResolver.selectedSystemVoiceId(id) { return v }
        if id.hasSuffix("/system-asr-online")  { return "asr-online" }
        if id.hasSuffix("/system-asr-offline") { return "asr-offline" }
        return ""   // bare sentinel / auto default
    }

    // MARK: - Group Row

    @ViewBuilder
    private func groupRow(_ group: ModelGroup) -> some View {
        let isSelected = isGroupSelected(group)

        HStack(spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundStyle(isSelected ? Color.accentColor : Color(UIColor.tertiaryLabel))
            Image(systemName: "square.stack.3d.up.fill")
                .font(.caption).foregroundStyle(.blue)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(group.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color(UIColor.label))
                    strategyBadge(group.strategy)
                }
                groupSubtitle(group)
            }

            Spacer()

            if case .all = config.groupScope,
               store.defaultPrimaryGroupId == group.id {
                // [T-default-badge-short] Own key, not the shared "Default":
                // the capsule needs the shortest idiomatic form ("Predet.",
                // "По умолч."), while the settings rows reusing "Default" keep
                // the full word. One line, never squeezed: a long translation
                // narrows the group name beside it instead of wrapping here.
                Text("Default (badge)", comment: "Short tag on the default model group in the model picker; keep it as short as possible")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.blue)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.blue.opacity(0.1))
                    .clipShape(Capsule())
                    .fixedSize()
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if expandedGroupIds.contains(group.id) {
                        _ = expandedGroupIds.remove(group.id)
                    } else {
                        expandedGroupIds.insert(group.id)
                    }
                }
            } label: {
                Image(systemName: expandedGroupIds.contains(group.id) ? "chevron.up" : "chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Color(UIColor.tertiarySystemFill))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("expand-group-" + group.id)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            config.onSelectGroup?(group)
            dismissIfNeeded()
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = "group:\(group.id)"
                MinisToast.show(AppLocalized("Copied: \(group.name)"))
            } label: {
                Label(AppLocalized("Copy Shortcut Model ID"), systemImage: "link")
            }
        }
    }

    private func isGroupSelected(_ group: ModelGroup) -> Bool {
        config.currentGroupId?() == group.id
    }

    @ViewBuilder
    private func groupSubtitle(_ group: ModelGroup) -> some View {
        if group.memberEntryIds.isEmpty {
            Text(AppLocalized("No models"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else if isGroupSelected(group),
                  let eid = config.currentEntryId?(),
                  let entry = store.entry(for: eid) {
            Text("→ \(entry.model.displayName)")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            let available = availableMemberCounts[group.id] ?? group.memberEntryIds.count
            let total = group.memberEntryIds.count
            if available == total {
                Text(AppLocalized("\(total) models"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else if available == 0 {
                Text(AppLocalized("\(total) models · all unavailable"))
                    .font(.caption)
                    .foregroundStyle(.red.opacity(0.7))
            } else {
                Text(AppLocalized("\(available)/\(total) available"))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func strategyBadge(_ strategy: RoutingStrategy) -> some View {
        HStack(spacing: 2) {
            Image(systemName: strategy == .fallback ? "arrow.down.circle" : "arrow.triangle.branch")
                .font(.system(size: 8))
            Text(strategy == .fallback ? "FB" : "LB")
                .font(.system(size: 9, weight: .medium, design: .rounded))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Color(UIColor.quaternarySystemFill))
        .clipShape(Capsule())
    }

    /// Body/row calls are dictionary-only: never a credential cache miss.
    private func memberUnavailableReason(_ entryId: String) -> String? {
        memberReasons[entryId]
    }

    private func computeMemberUnavailableReason(_ entryId: String) -> String? {
        // Resolve the entry — real store entry, or a virtual built-in (System)
        // entry. A model that needs no credential (offline built-in) is always
        // available, so it short-circuits BEFORE the instance/credential checks.
        // This is property-driven: no "is this System?" branch here.
        guard let entry = store.entry(for: entryId) ?? Self.systemEntry(for: entryId) else {
            return AppLocalized("Model not found")
        }
        if !entry.displayTraits.requiresCredential { return nil }
        if entry.isHidden { return AppLocalized("Hidden") }
        // [T-model-absence-grace] The provider has stopped listing this model.
        // The entry is retained (with its overrides) through the grace window,
        // but routing must not pick it in the meantime — a request would go to a
        // model the endpoint no longer serves. Reported like "Hidden" so group
        // fallback skips it and the row explains itself, rather than the entry
        // disappearing and taking the user's settings with it.
        if entry.isUnavailableFromProvider { return AppLocalized("Not listed by provider") }
        guard let instance = store.instance(for: entry.providerInstanceId) else {
            return AppLocalized("Provider not found")
        }
        if !instance.isEnabled { return AppLocalized("Provider disabled") }
        guard let available = credentialAvailability[instance.id] else {
            return AppLocalized("Checking credentials...")
        }
        if !available { return AppLocalized("Not signed in") }
        return nil
    }

    /// Maps an entry id that refers to the built-in System engine to the matching
    /// virtual entry, nil for regular ids. Order matters:
    ///   1. A SPECIFIC voice id ("…/com.apple.voice.…") → a real per-voice entry
    ///      carrying that voice's localized display name (so a group lists e.g.
    ///      "Samantha (English, Female voice)", NOT the generic "System Voice").
    ///   2. The TTS auto default ("…/output" / "…/system-tts") → .systemTTS.
    ///   3. The ASR Online/Offline variants ("…/system-asr-online|offline").
    ///   4. Everything else (bare sentinel, "…/system-asr", "…/input") → .systemASR.
    @MainActor
    static func systemEntry(for id: String) -> ModelEntry? {
        guard VoiceProviderResolver.isSystemEntry(id) else { return nil }
        if let voiceId = VoiceProviderResolver.selectedSystemVoiceId(id) {
            // The voice IS a TTS voice member. If it's currently installed, use its
            // rich localized name; if NOT installed on this device (e.g. a synced
            // group picked a voice this device doesn't have), still render it as a
            // TTS entry with a name derived from the identifier — never fall through
            // to the generic ASR row (which showed the wrong "System Speech
            // Recognition" + mic icon for uninstalled voices).
            let name: String
            if let voice = AVSpeechSynthesisVoice(identifier: voiceId) {
                name = SystemVoiceCatalog.displayName(for: voice)
            } else {
                // Not installed on this device (e.g. a synced group named a voice
                // this device lacks). Derive "Tingting (zh-CN) · not installed" from
                // the identifier "com.apple.voice.super-compact.zh-CN.Tingting".
                let parts = voiceId.split(separator: ".").map(String.init)
                let leaf = parts.last ?? voiceId
                let lang = parts.count >= 2 ? parts[parts.count - 2] : ""
                let notInstalled = AppLocalized("not installed", comment: "voice pack not downloaded")
                name = lang.isEmpty ? "\(leaf) · \(notInstalled)" : "\(leaf) (\(lang)) · \(notInstalled)"
            }
            return ModelEntry(
                providerInstanceId: SystemVoiceProvider.builtinProviderId,
                model: LLMModel(
                    id: voiceId,
                    displayName: name,
                    provider: SystemVoiceProvider.builtinProviderId,
                    modalityOverride: [.audioOutput]),
                isHidden: true)
        }
        if id.hasSuffix("/output") || id.hasSuffix("/system-tts") { return .systemTTS }
        if id.hasSuffix("/system-asr-online") { return .systemASROnline }
        if id.hasSuffix("/system-asr-offline") { return .systemASROffline }
        return .systemASR
    }

    /// Instance variant that resolves a bare sentinel by the picker's own
    /// modality preference (TTS context → System Voice).
    private func systemVirtualEntry(forMemberId id: String) -> ModelEntry {
        // A specific voice id → its real per-voice entry (localized voice name).
        if VoiceProviderResolver.selectedSystemVoiceId(id) != nil,
           let e = Self.systemEntry(for: id) { return e }
        if id.hasSuffix("/output") || id.hasSuffix("/system-tts") { return .systemTTS }
        if id.hasSuffix("/input") || id.hasSuffix("/system-asr") { return .systemASR }
        // Bare sentinel — pick by the picker's modality preference.
        if config.effectivePreferModality?.contains(where: { $0 == .audioOutput }) == true {
            return .systemTTS
        }
        return .systemASR
    }

    @ViewBuilder
    private func groupMemberRows(_ group: ModelGroup) -> some View {
        if group.memberEntryIds.isEmpty {
            Text("No models in this group")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 30)
                .padding(.vertical, 4)
        } else {
            ForEach(group.memberEntryIds, id: \.self) { entryId in
                // System member ids never resolve via store.entry — in a voice
                // context (audio preference active) render the virtual System
                // entry (selectable) instead of "Model not found". In non-voice
                // contexts (e.g. the session picker listing a voice group) fall
                // through to the unavailable row so System can't be bound as a
                // chat model.
                if VoiceProviderResolver.isSystemEntry(entryId), config.effectivePreferModality != nil {
                    expandedEntryRow(systemVirtualEntry(forMemberId: entryId), parentGroup: group)
                        .padding(.leading, 30)
                } else if let reason = memberUnavailableReason(entryId) {
                    unavailableMemberRow(entryId: entryId, reason: reason, group: group)
                        .padding(.leading, 30)
                } else if let entry = store.entry(for: entryId) {
                    expandedEntryRow(entry, parentGroup: group)
                        .padding(.leading, 30)
                }
            }
        }
    }

    @ViewBuilder
    private func expandedEntryRow(_ entry: ModelEntry, parentGroup: ModelGroup) -> some View {
        let isSystem = VoiceProviderResolver.isSystemEntry(entry.providerInstanceId)
        let isActive = (config.currentGroupId?() == parentGroup.id && config.currentEntryId?() == entry.id)
            || (isSystem && VoiceProviderResolver.isSystemEntry(config.currentEntryId?()))
        let disabled = config.isDisabled?(entry) ?? false

        HStack(spacing: 10) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 17))
                .foregroundStyle(isActive ? Color.accentColor : Color(UIColor.quaternaryLabel))

            providerDot(entry.model.provider)
                .opacity(disabled ? 0.4 : 1)

            VStack(alignment: .leading, spacing: 1) {
                // [T-model-row-premature-wrap] Name + tags on ONE line whenever
                // they fit; otherwise the name keeps the full width and the tags
                // move to their own line. A plain HStack instead wrapped the NAME
                // to make room for the fixed-size tags ("Claude / Sonnet 5 [pill]
                // [Active]"), and a wrapped text is only as wide as its longest
                // line, which left the unused space on the right.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .quotaCapCenter, spacing: 4) {
                        memberRowName(entry, disabled: disabled)
                            .fixedSize(horizontal: true, vertical: false)
                        memberRowTags(entry, isSystem: isSystem, isActive: isActive, disabled: disabled)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        memberRowName(entry, disabled: disabled)
                        HStack(alignment: .center, spacing: 4) {
                            memberRowTags(entry, isSystem: isSystem, isActive: isActive, disabled: disabled)
                        }
                    }
                }
                HStack(spacing: 4) {
                    if let instanceLabel = store.instance(for: entry.providerInstanceId)?.label {
                        Text(instanceLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Text(entry.model.id)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            // [T-model-row-premature-wrap] The column takes the free width
            // itself. A bare Spacer() here cost its minimum length plus one
            // more 10 pt stack gap even with nothing to push apart, which
            // wrapped the name and the provider · id line early.
            .frame(maxWidth: .infinity, alignment: .leading)

            quickTestButton(entry)

            // Group members are a second rendering path for the SAME entry.
            // Previously only API rows mounted an observer, so this visible
            // copy could never display a completed measurement.
            LatencyBadgeCell(entryId: entry.id, source: "group")
                .id(entry.id)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !disabled else { return }
            if let inGroup = config.onSelectInGroup {
                inGroup(entry, parentGroup)
            } else {
                config.onSelect?(entry)
            }
            dismissIfNeeded()
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = "entry:\(entry.compositeKey)"
                MinisToast.show(AppLocalized("Copied: \(entry.model.displayName)"))
            } label: {
                Label(AppLocalized("Copy Shortcut Model ID"), systemImage: "link")
            }
        }
    }

    /// Model name on a group member row.
    private func memberRowName(_ entry: ModelEntry, disabled: Bool) -> some View {
        Text(entry.model.displayName)
            .font(.subheadline)
            .foregroundStyle(disabled ? Color(UIColor.tertiaryLabel) : Color(UIColor.label))
            .alignmentGuide(.quotaCapCenter) { $0.quotaCapCenter }
    }

    /// Tags after a group member's name: quota pill, Active badge, "unavailable".
    @ViewBuilder
    private func memberRowTags(_ entry: ModelEntry, isSystem: Bool, isActive: Bool, disabled: Bool) -> some View {
        // [T-quota-group-member-pill] Group rows have no provider header, so the
        // model's (or its account's) quota sits right after the name, before the
        // Active badge; tap → quota sheet.
        if !isSystem {
            ModelQuotaMemberPill(instanceId: entry.providerInstanceId,
                                 modelId: entry.baseModel.id) {
                quotaDetailProvider = ProviderEditTarget(id: entry.providerInstanceId)
            }
        }
        if isActive {
            activeBadge
        }
        if disabled {
            Text("unavailable", comment: "Modality-incompatible model tag")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.orange)
        }
    }

    /// [T-ios-picker-prune-dangling-member] True when this member refers to an
    /// entry that no longer exists at all — the "Model not found" case, where
    /// the row can only render the bare id because there is nothing to resolve.
    ///
    /// Deliberately narrower than "unavailable". The other reasons
    /// (Hidden / Provider disabled / Not signed in / Provider not found) all
    /// describe a member whose entry is still present and whose row will come
    /// back the moment the user signs in or re-enables the provider; offering
    /// to delete those would turn a transient state into permanent config loss.
    /// Only a member with no entry behind it is safe to offer for removal.
    private func isDanglingMember(_ entryId: String) -> Bool {
        store.entry(for: entryId) == nil && Self.systemEntry(for: entryId) == nil
    }

    /// Drop one dangling member from a group.
    ///
    /// Routed through `store.updateGroup`, which diffs the prior member list
    /// against the new one and stamps `removedMembers[id] = now`. That
    /// tombstone is what makes the removal survive the inbound union-merge on
    /// other devices — mutating `memberEntryIds` in place without it would let
    /// the next sync from a peer resurrect the row.
    private func removeDanglingMember(_ entryId: String, from group: ModelGroup) {
        guard var fresh = store.group(for: group.id) else { return }
        guard fresh.memberEntryIds.contains(entryId) else { return }
        fresh.memberEntryIds.removeAll { $0 == entryId }
        store.updateGroup(fresh, orderReason: "user-delete")
        MinisToast.show(AppLocalized("Removed from group"))
    }

    @ViewBuilder
    private func unavailableMemberRow(entryId: String, reason: String, group: ModelGroup) -> some View {
        let entry = store.entry(for: entryId)
        HStack(spacing: 10) {
            Image(systemName: "circle")
                .font(.system(size: 17))
                .foregroundStyle(Color(UIColor.quaternaryLabel))

            if let entry {
                providerDot(entry.model.provider)
                    .opacity(0.4)

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.model.displayName)
                        .font(.subheadline)
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                    HStack(spacing: 4) {
                        if let instanceLabel = store.instance(for: entry.providerInstanceId)?.label {
                            Text(instanceLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.tertiary)
                        }
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.quaternary)
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.red.opacity(0.7))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entryId.components(separatedBy: "/").last ?? entryId)
                        .font(.subheadline)
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.red.opacity(0.7))
                }
            }

            Spacer()

            // [T-ios-picker-prune-dangling-member] A one-tap prune for members
            // whose entry is gone. The loader deliberately PRESERVES unresolved
            // UUID members (a member missing from the store may just be a
            // sync gap, not a stale id), so the app cannot prune these on its
            // own — which leaves the user looking at rows of raw UUIDs with no
            // way to clear them. This button is that way.
            //
            // Only for genuinely dangling members: see `isDanglingMember`.
            if isDanglingMember(entryId) {
                Button {
                    removeDanglingMember(entryId, from: group)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.red.opacity(0.8))
                }
                // The row sits inside a tappable list; without this the button's
                // tap would also fall through to the row behind it.
                .buttonStyle(.borderless)
                .accessibilityLabel(AppLocalized("Remove from group"))
            }
        }
    }

    // MARK: - Instance Section

    @ViewBuilder
    private func instanceSection(_ item: (instance: ProviderInstance, entries: [ModelEntry])) -> some View {
        let isCollapsed = searchText.isEmpty && collapsedInstanceIds.contains(item.instance.id)
        // When collapsed, surface the currently-selected entry (if it lives in
        // this section) rather than blindly the first — so the active model stays
        // visible with its checkmark even while the section is folded.
        let collapsedEntry: [ModelEntry] = {
            if !isMulti, config.currentGroupId?() == nil, let eid = config.currentEntryId?() {
                // System selection may be the bare sentinel — match by row key.
                if VoiceProviderResolver.isSystemEntry(item.instance.id),
                   let sel = item.entries.first(where: { Self.systemRowKey($0.id) == Self.systemRowKey(eid) }) {
                    return [sel]
                }
                if let selected = item.entries.first(where: { $0.id == eid }) {
                    return [selected]
                }
            }
            return Array(item.entries.prefix(1))
        }()
        let visibleEntries = isCollapsed ? collapsedEntry : item.entries
        Section {
            ForEach(visibleEntries) { entry in
                // [T-speedtest-live-update] The cell observes the store itself;
                // this call only hands over a reference, it reads no value.
                entryRow(entry)
            }
            if isCollapsed && item.entries.count > 1 {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        _ = collapsedInstanceIds.remove(item.instance.id)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .medium))
                        Text(AppLocalized("Show \(item.entries.count) models"))
                            .font(.caption)
                    }
                    .foregroundStyle(.tint)
                }
            }
        } header: {
            HStack(spacing: 8) {
                // [T-picker-provider-edit] A long provider name truncates rather
                // than pushing the two fixed-size buttons off the row.
                Text(item.instance.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                // [T-provider-quota P2] The account's balance / quota, the only
                // place a shared pool is shown in the picker. Empty without data.
                QuotaSectionHeaderBadge(instanceId: item.instance.id) {
                    quotaDetailProvider = ProviderEditTarget(id: item.instance.id)
                }
                Spacer(minLength: 8)
                if let target = Self.providerEditTarget(forSectionInstanceId: item.instance.id,
                                                        storedInstanceIds: storedInstanceIds) {
                    if speedTestableInstanceIds.contains(item.instance.id) {
                        InstanceSpeedTestButton(instanceId: item.instance.id, label: item.instance.label,
                                                export: exportSpeedTestDiagnostics) {
                            Task {
                                await ChatOptimizer.shared.speedTestInstance(
                                    instanceId: item.instance.id, sessionId: config.currentSessionId?())
                            }
                        }
                    }
                    // [T-picker-provider-edit] Edit sits LEFT of the chevron and is
                    // its own plain button, so a tap here never folds the section.
                    // [T-picker-provider-edit-text] Styled exactly like the Model
                    // Groups header's "Edit" link (caption text, tint, plain) so
                    // the page has one edit idiom; the spoken label still names
                    // the provider. One line and fixedSize, so a long provider
                    // name truncates instead of wrapping or hiding it.
                    Button {
                        editingProvider = target
                    } label: {
                        Text("Edit")
                            .font(.caption)
                            .textCase(nil)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .fixedSize()
                    .accessibilityLabel(Text("Edit \(item.instance.label)"))
                }
                if searchText.isEmpty && item.entries.count > 1 {
                    let collapsed = collapsedInstanceIds.contains(item.instance.id)
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if collapsed {
                                _ = collapsedInstanceIds.remove(item.instance.id)
                            } else {
                                collapsedInstanceIds.insert(item.instance.id)
                            }
                        }
                    } label: {
                        Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Color(UIColor.tertiarySystemFill))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .textCase(nil)
                }
            }
        }
    }

    // MARK: - Entry Row

    private func entryRow(_ entry: ModelEntry) -> some View {
        let disabled = config.isDisabled?(entry) ?? false
        let traits = entry.displayTraits
        let isSelected: Bool = {
            if isMulti { return selectedEntryIds.contains(entry.id) }
            guard config.currentGroupId?() == nil, let eid = config.currentEntryId?() else { return false }
            // Built-in System entries select by their row key (voice / asr-online|
            // offline / auto), since the stored selection may be the bare sentinel;
            // regular entries match by exact id.
            if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                return VoiceProviderResolver.isSystemEntry(eid)
                    && Self.systemRowKey(eid) == Self.systemRowKey(entry.id)
            }
            return eid == entry.id
        }()

        // Tap-gesture pattern (not a Button wrapper) so the trailing Quick Test
        // Button nests correctly — a Button inside a Button's label doesn't route
        // taps in SwiftUI.
        return HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isSelected ? Color.accentColor : Color(UIColor.tertiaryLabel))

                Image(systemName: traits.iconSymbol)
                    .font(.system(size: 11))
                    .foregroundStyle(traits.tint)
                    .frame(width: 14)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(entry.model.displayName)
                            .font(.subheadline)
                            .foregroundStyle(disabled ? Color(UIColor.tertiaryLabel) : Color(UIColor.label))
                        if !isMulti, config.currentGroupId?() != nil,
                           config.currentEntryId?() == entry.id {
                            activeBadge
                        }
                    }
                    // [T-model-row-premature-wrap] The id line has the same trap as
                    // the group rows' name line: in one HStack the fixed-width tags
                    // keep their width and the id wraps into the rest, only as wide
                    // as its longest line ("mimo-v2.6-" / "pro-ultraspeed" in 91 pt
                    // of a 245 pt column). One line when it all fits; otherwise the
                    // id keeps the full width and the tags drop below it.
                    let badges = traits.subtitle == nil ? modalityBadges(entry.model) : []
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            entryRowSubtitle(entry, traits: traits)
                                .fixedSize(horizontal: true, vertical: false)
                            if !badges.isEmpty {
                                Text("·")
                                    .font(.caption2)
                                    .foregroundStyle(.quaternary)
                            }
                            entryRowTags(badges, disabled: disabled)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            entryRowSubtitle(entry, traits: traits)
                            if !badges.isEmpty || disabled {
                                HStack(spacing: 4) {
                                    entryRowTags(badges, disabled: disabled)
                                }
                            }
                        }
                    }
                }
                // [T-model-row-premature-wrap] Same fix as the group rows: the
                // column takes the free width instead of a Spacer.
                .frame(maxWidth: .infinity, alignment: .leading)

                // Availability stays before the trailing latency result.
                Image(systemName: "wifi")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isEntryUnavailable(entry) ? Color(UIColor.tertiaryLabel) : Color.green)
                    .frame(width: 18)

                quickTestButton(entry)

                // One concrete fixed-width slot, including the unmeasured case.
                // minWidth on an empty Group did not reserve a layout child.
                LatencyBadgeCell(entryId: entry.id)
                    .id(entry.id) // stable leaf identity across List row reuse
        }
        .opacity(disabled ? 0.6 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !disabled else { return }
            if isMulti {
                toggleSelection(entry.id)
            } else {
                config.onSelect?(entry)
                dismissIfNeeded()
            }
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = "entry:\(entry.compositeKey)"
                MinisToast.show(AppLocalized("Copied: \(entry.model.displayName)"))
            } label: {
                Label(AppLocalized("Copy Shortcut Model ID"), systemImage: "link")
            }
        }
    }

    /// Quota hint + the subtitle (built-ins) or raw model id (cloud models).
    @ViewBuilder
    private func entryRowSubtitle(_ entry: ModelEntry, traits: ModelDisplayTraits) -> some View {
        HStack(spacing: 4) {
            // [T-provider-quota P2] Only a warning on a pool bound to
            // THIS model; the shared account is on the section header.
            ModelQuotaHintView(instanceId: entry.providerInstanceId,
                               modelId: entry.baseModel.id)
            // Subtitle from traits (e.g. "iOS built-in, works offline")
            // for built-ins; the raw model id for cloud models.
            Text(traits.subtitle ?? entry.model.id)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    /// A List leaf observes ONLY its stable entry object, never the full cache.
    @MainActor
    private struct LatencyBadgeCell: View {
        @ObservedObject private var state: ModelLatencyEntryState
        let entryId: String
        let source: String

        init(entryId: String, source: String = "api") {
            self.init(entryId: entryId, optimizer: ChatOptimizer.shared, source: source)
        }

        init(entryId: String, optimizer: ChatOptimizer, source: String = "api") {
            self.entryId = entryId
            self.source = source
            _state = ObservedObject(wrappedValue: optimizer.latencyState.entry(id: entryId))
        }

        var body: some View {
            let _ = ModelLatencyDiagnostics.shared.badgeBody(id: entryId, state: state, source: source)
            // Only completed probes have numeric badges. No elapsed-time
            // TimelineView, timer, or clock is used while a request is running.
            ZStack(alignment: .trailing) {
                Color.clear
                if state.result.phase == .running {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 18, height: 18)
                        .accessibilityLabel(Text("Latency test running", tableName: "SpeedTest"))
                } else if state.result.phase == .queued {
                    if isRateLimited {
                        rateLimitedBadge
                    } else {
                        Image(systemName: "clock")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                            .accessibilityLabel(Text("Latency test queued", tableName: "SpeedTest"))
                    }
                } else {
                    finishedBadge
                }
            }
            .frame(width: 48, height: 18, alignment: .trailing)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("latency-" + source + "-" + entryId)
            .accessibilityValue(state.result.phase.rawValue)
            .onAppear {
                ModelLatencyDiagnostics.shared.record("badge-mounted", id: entryId,
                    object: state.diagnosticIdentity, phase: state.result.phase, source: source)
            }
            .onDisappear {
                ModelLatencyDiagnostics.shared.record("badge-unmounted", id: entryId,
                    object: state.diagnosticIdentity, phase: state.result.phase, source: source)
            }
        }

        private var isRateLimited: Bool {
            let error = state.result.error?.lowercased() ?? ""
            return error.contains("rate limited") || error.contains("rate limit")
                || error.contains("429") || error.contains("too many requests")
        }

        /// [T-probe-empty-reply] A completed-but-empty probe. Shown as its own
        /// orange badge rather than the red ✗, because the model is reachable —
        /// only the probe's answer was empty.
        private var isEmptyReply: Bool {
            (state.result.error ?? "").contains(ChatOptimizer.emptyReplyStatus)
        }

        private var rateLimitedBadge: some View {
            HStack(spacing: 2) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text("429")
            }
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.orange)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                state.result.seconds.map {
                    Text("Rate limited; last successful latency: \(String(format: "%.1fs", $0))", tableName: "SpeedTest")
                } ?? Text("Rate limited", tableName: "SpeedTest")
            )
        }

        private var finishedBadge: some View {
            let text = state.result.seconds.map { String(format: "%.1fs", $0) }
            let failed = state.result.error != nil && text == nil
            return Group {
                if state.result.error == ChatOptimizer.notTestedStatus {
                    Text("Not tested", tableName: "SpeedTest")
                        .font(.system(size: 9, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(.secondary)
                } else if isRateLimited {
                    rateLimitedBadge
                } else if isEmptyReply, text == nil {
                    HStack(spacing: 2) {
                        Image(systemName: "text.bubble")
                        Text("empty", tableName: "SpeedTest")
                    }
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("The model answered with no text", tableName: "SpeedTest"))
                } else if let text {
                    Text(text)
                        .font(.system(size: 9, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .accessibilityLabel(Text("Response latency: \(text)", tableName: "SpeedTest"))
                } else if state.result.isTimeout {
                    HStack(spacing: 2) {
                        Image(systemName: "clock")
                        Text("Timed out", tableName: "SpeedTest")
                    }
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Speed test timed out; model availability is unknown", tableName: "SpeedTest"))
                } else if failed {
                    // A failed speed test remains a soft signal, not availability.
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.red)
                        .frame(width: 18)
                        .accessibilityLabel(Text("Latency test failed", tableName: "SpeedTest"))
                } else {
                    Color.clear.accessibilityLabel(Text("Latency unmeasured", tableName: "SpeedTest"))
                }
            }
        }
    }

    /// The manual speed-test toolbar button. Observes only shared run status.
    @MainActor
    private struct SpeedTestButton: View {
        @ObservedObject private var status = ChatOptimizer.shared.speedTestStatus
        let export: () -> Void
        let action: () -> Void

        var body: some View {
            SpeedTestPressControl(isDisabled: status.running && status.includesAllAccounts,
                                  action: action, export: export) {
                if status.running {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        if let p = status.progress {
                            Text(p).font(.caption2.monospacedDigit())
                        }
                        if status.skipped > 0 {
                            Text("\(status.skipped) skipped").font(.caption2)
                        }
                    }
                } else {
                    Image(systemName: "speedometer")
                }
            }
            // The control gates taps only; diagnostics stay available while running.
            .accessibilityLabel(Text("Speed-test all models"))
            .accessibilityIdentifier("speedtest-all")
        }
    }

    /// Per-API header control. An explicitly requested full scope remains
    /// disabled until the shared batch ends, preventing duplicate full requests.
    @MainActor
    private struct InstanceSpeedTestButton: View {
        @ObservedObject private var status = ChatOptimizer.shared.speedTestStatus
        let instanceId: String
        let label: String
        let export: () -> Void
        let action: () -> Void

        var body: some View {
            let joined = status.running ? status.instances[instanceId] : nil
            let isDisabled = joined != nil && (status.includesAllAccounts || status.fullInstanceIds.contains(instanceId))
            SpeedTestPressControl(isDisabled: isDisabled, action: action, export: export) {
                HStack(spacing: 3) {
                    if let joined {
                        if joined.done < joined.total || joined.total == 0 {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "checkmark")
                        }
                        Text("\(joined.displayedPosition)/\(joined.total)")
                            .monospacedDigit()
                        if joined.skipped > 0 {
                            Text("\(joined.skipped) skipped")
                        }
                    } else {
                        Image(systemName: "speedometer")
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .textCase(nil)
            .fixedSize()
            // Only taps are gated. Long-press export must work mid-run too.
            .accessibilityLabel(Text("Speed-test all models in \(label)"))
            .accessibilityIdentifier("speedtest-api-" + instanceId)
        }
    }

    /// [T-speedtest-unavailable] Grey wifi ONLY when the provider has delisted the
    /// model. A failed speed test is a SOFT signal (transient network/auth blip)
    /// and must NOT grey out a model the user knows works — so `errors` never
    /// drives the wifi. The latency badge still shows a short failure hint.
    private func isEntryUnavailable(_ entry: ModelEntry) -> Bool {
        entry.isUnavailableFromProvider
    }

    /// Modality tags and the "unavailable" tag, as HStack children.
    @ViewBuilder
    private func entryRowTags(_ badges: [String], disabled: Bool) -> some View {
        ForEach(badges, id: \.self) { badge in
            Text(badge)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color(UIColor.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        if disabled {
            Text("unavailable", comment: "Modality-incompatible model tag")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.orange)
        }
    }

    // MARK: - Empty State

    private var emptySection: some View {
        Section {
            VStack(spacing: 8) {
                Image(systemName: searchText.isEmpty ? "cpu" : "magnifyingglass")
                    .font(.system(size: 28))
                    .foregroundStyle(.quaternary)
                Text(searchText.isEmpty ? "No models available" : "No results")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(searchText.isEmpty
                     ? "Configure providers in Settings to see models here."
                     : "Try a different search term.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }

    // MARK: - Helpers

    private func dismissIfNeeded() {
        if config.dismissOnSelect { dismiss() }
    }

    @ViewBuilder
    private func providerDot(_ provider: String) -> some View {
        Circle()
            .fill(providerColor(provider))
            .frame(width: 6, height: 6)
    }

    private func providerColor(_ provider: String) -> Color {
        ModelEntry.providerTint(provider)
    }

    private func modalityBadges(_ model: LLMModel) -> [String] {
        let m = model.capabilities.supportedModalities
        var badges: [String] = []
        if m.contains(.imageInput)  { badges.append("img") }
        if m.contains(.audioInput)  { badges.append("audio") }
        if m.contains(.videoInput)  { badges.append("video") }
        if m.contains(.pdfInput)    { badges.append("pdf") }
        if m.contains(.imageOutput) { badges.append("img-out") }
        if m.contains(.audioOutput) { badges.append("audio-out") }
        if m.contains(.videoOutput) { badges.append("video-out") }
        return badges
    }

    private func toggleSelection(_ entryId: String) {
        if selectedEntryIds.contains(entryId) {
            selectedEntryIds.remove(entryId)
        } else {
            selectedEntryIds.insert(entryId)
        }
    }

    // MARK: - Cache-first loading [T-picker-cache-first]

    /// A cold rebuild yields once to presentation, but still runs on MainActor:
    /// candidateFilter/system voice APIs are not safe to move to another actor.
    /// This work runs only when value inputs change, never while drawing rows.
    private func loadSections() {
        let input = sectionInput
        guard sectionsInput != input || sections == nil else { return }
        refreshTask?.cancel()
        if let cached = SectionCache.read(key: input) {
            publishSections(cached, input: input)
            return
        }
        let snapshot = store.config
        refreshTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, sectionInput == input else { return }
            let rebuilt = buildSections(snapshot: snapshot, input: input)
            guard !Task.isCancelled, sectionInput == input else { return }
            SectionCache.write(key: input, value: rebuilt)
            publishSections(rebuilt, input: input)
        }
    }

    private func publishSections(_ value: [InstanceSection], input: SectionInput) {
        // Publish even when IDs match: provider labels, capability overrides,
        // hidden/absence flags and model metadata may have changed in place.
        sections = value
        sectionsInput = input
        storedInstanceIds = store.config.instances.map(\.id)
        sectionsGeneration &+= 1
        updateSearchProjection()
    }

    private func publishMemberReasons() {
        var reasons: [String: String] = [:]
        var counts: [String: Int] = [:]
        for group in store.config.modelGroups {
            var available = 0
            for id in group.memberEntryIds {
                let reason = reasons[id] ?? computeMemberUnavailableReason(id)
                if let reason { reasons[id] = reason } else { available += 1 }
            }
            counts[group.id] = available
        }
        // A provider/auth change does not need to redraw unrelated rows if the
        // projected availability is unchanged.
        if reasons != memberReasons { memberReasons = reasons }
        if counts != availableMemberCounts { availableMemberCounts = counts }
    }

    // ProviderInstance is an immutable value snapshot here (strings/enums/bools/
    // Date only). The shared store, SwiftUI state and closures never cross the
    // actor boundary. Local unchecked conformance avoids changing shared models
    // and supports the app's Swift 5 concurrency mode.
    private struct CredentialProbeSnapshot: @unchecked Sendable {
        let instances: [ProviderInstance]
    }

    private func availabilityScope(for ids: [String]) -> ModelPickerAvailabilityScope {
        ModelPickerAvailabilityScope(generation: availabilityGeneration,
            revision: store.configEpoch, authRevision: store.authRevision,
            credentialStamps: Dictionary(uniqueKeysWithValues: ids.map {
                ($0, ProviderCredentialCache.shared.cheapCredentialStamp(for: $0))
            }))
    }

    private func refreshMemberAvailability() {
        availabilityTask?.cancel()
        availabilityGeneration &+= 1
        // Resolve legacy member aliases using the store's existing entryIndex.
        let memberIds = Set(store.config.modelGroups.flatMap(\.memberEntryIds))
        let providerIds = Set(memberIds.compactMap { id -> String? in
            guard let entry = store.entry(for: id), entry.displayTraits.requiresCredential else { return nil }
            return entry.providerInstanceId
        })
        let instances = store.config.instances.filter { providerIds.contains($0.id) && $0.isEnabled }
        let ids = Array(Set(instances.map(\.id)))
        let captured = availabilityScope(for: ids)
        let fresh = ModelPickerAvailabilityFence.isFresh(publishedAt: availabilityPublishedAt,
                                                        now: ProcessInfo.processInfo.systemUptime)
        if publishedAvailabilityScope?.sameIdentity(as: captured) != true || !fresh {
            // Auth/account/epoch changes must not briefly resurrect old success.
            credentialAvailability = [:]
            availabilityPublishedAt = nil
        }
        publishMemberReasons()
        guard scenePhase == .active, !instances.isEmpty else { return }
        let snapshot = CredentialProbeSnapshot(instances: instances)
        availabilityTask = Task { @MainActor in
            let worker = Task.detached(priority: .utility) { [snapshot] in
                let byID = Dictionary(snapshot.instances.map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
                return ModelPickerCredentialProjection.resolve(snapshot.instances.map(\.id)) { id in
                    guard !Task.isCancelled, let instance = byID[id] else { return false }
                    // Do not use hasAnyCredential's shared L2: an old probe may
                    // otherwise repopulate L2 after an account invalidation.
                    return instance.computeHasAnyCredential()
                }
            }
            let resolved = await withTaskCancellationHandler(operation: {
                await worker.value
            }, onCancel: { worker.cancel() })
            guard ModelPickerAvailabilityFence.canPublish(captured: captured,
                current: availabilityScope(for: ids), cancelled: Task.isCancelled,
                active: scenePhase == .active) else { return }
            credentialAvailability = resolved
            publishedAvailabilityScope = captured
            availabilityPublishedAt = ProcessInfo.processInfo.systemUptime
            publishMemberReasons()
        }
    }

    private func seedCollapse() {
        // [T-picker-cache-first] Nothing to seed from until rows exist; on the
        // cold path this is re-run once the first build publishes.
        guard !collapseSeeded, sections != nil else { return }
        collapseSeeded = true
        // Voice pickers (Voice Input / Output group binding, or an explicit audio
        // modality preference) exist specifically to browse and add TTS/ASR voices.
        // Dedicated voice providers carry many rows (Azure TTS ~39 voices, Doubao
        // 8, MiMo 9), so the default ">1 model → collapse to one row + Show N"
        // behavior hid every voice but the first behind a disclosure — users
        // reported the voices as "missing" from the Add Models list. In a voice
        // scenario, keep all sections expanded so every voice is immediately
        // visible. Non-voice pickers are unaffected.
        let prefs = config.effectivePreferModality
        let isVoiceScenario = prefs?.contains { $0 == .audioInput || $0 == .audioOutput } == true
        guard !isVoiceScenario else {
            collapsedInstanceIds = []
            return
        }
        var ids = Set<String>()
        // System is now an ordinary entry in the section list (its synthetic
        // instance), so this single loop collapses it too when it has >1 model
        // (the ~60 voice roster shouldn't fill the list).
        // [T-picker-cache-first] Seeds from whatever is loaded now; re-seeded
        // when the first async build lands (see `.onChange(of: sections)`).
        for item in (sections ?? []) where item.entries.count > 1 {
            ids.insert(item.instance.id)
        }
        collapsedInstanceIds = ids
    }
}

// MARK: - Clear speed-test diagnostics menu (iOS 16+)

/// The label is not a SwiftUI Button: there is exactly one tap recognizer, and
/// it must lose to long-press. A successful hold can never start a speed test.
private struct SpeedTestPressControl<Label: View>: View {
    let isDisabled: Bool
    let action: () -> Void
    let export: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        label()
            .frame(minWidth: 44, minHeight: 44)
            .opacity(isDisabled ? 0.45 : 1)
            .overlay {
                SpeedTestPressSurface(isDisabled: isDisabled, action: action, export: export)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if !isDisabled { action() } }
            .accessibilityAction(named: Text("Export speed-test diagnostics", tableName: "SpeedTest"), export)
    }
}

private struct SpeedTestPressSurface: UIViewRepresentable {
    let isDisabled: Bool
    let action: () -> Void
    let export: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.5
        hold.allowableMovement = 10 // scrolling fails the hold instead of opening a menu
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))
        tap.require(toFail: hold)
        view.addGestureRecognizer(hold)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.parent = self }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.menu?.dismiss() }

    @MainActor final class Coordinator: NSObject {
        var parent: SpeedTestPressSurface
        weak var menu: SpeedTestDiagnosticsMenu?
        init(_ parent: SpeedTestPressSurface) { self.parent = parent }
        @objc func tap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, !parent.isDisabled else { return }
            parent.action()
        }
        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let anchor = gesture.view, let window = anchor.window else { return }
            menu = SpeedTestDiagnosticsMenu.show(in: window, anchor: anchor, export: parent.export)
        }
    }
}

/// Pure geometry shared by the UIKit overlay and the native Swift regression.
private enum SpeedTestMenuLayout {
    static func frame(anchor: CGRect, available: CGRect, size: CGSize) -> CGRect {
        let width = min(size.width, available.width)
        let height = min(size.height, available.height)
        let below = anchor.maxY + 8
        let preferredY = below + height <= available.maxY ? below : anchor.minY - 8 - height
        return CGRect(x: max(available.minX, min(anchor.midX - width / 2, available.maxX - width)),
                      y: max(available.minY, min(preferredY, available.maxY - height)),
                      width: width, height: height)
    }
}

/// No presentation controller, material, dimming layer or snapshot: the actual
/// page remains untouched underneath this transparent window child. Only the
/// opaque menu card draws pixels. Adding it to the source window also covers
/// navigation/toolbars without relying on List preference propagation.
@MainActor private final class SpeedTestDiagnosticsMenu: UIView {
    private static weak var active: SpeedTestDiagnosticsMenu?
    private weak var anchor: UIView?
    private let card = UIButton(type: .system)
    private let export: () -> Void

    static func show(in window: UIWindow, anchor: UIView, export: @escaping () -> Void) -> SpeedTestDiagnosticsMenu {
        active?.dismiss()
        let menu = SpeedTestDiagnosticsMenu(anchor: anchor, export: export)
        menu.frame = window.bounds
        menu.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(menu)
        active = menu
        menu.setNeedsLayout()
        menu.layoutIfNeeded()
        UIAccessibility.post(notification: .screenChanged, argument: menu.card)
        return menu
    }

    private init(anchor: UIView, export: @escaping () -> Void) {
        self.anchor = anchor
        self.export = export
        super.init(frame: .zero)
        backgroundColor = .clear
        accessibilityViewIsModal = true
        accessibilityIdentifier = "speedtest-diagnostics-menu"

        let outside = UIControl()
        outside.backgroundColor = .clear
        outside.frame = bounds
        outside.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        outside.isAccessibilityElement = false
        outside.addTarget(self, action: #selector(close), for: .touchUpInside)
        // A drag outside closes the overlay too; the next drag scrolls normally.
        outside.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(outsidePan(_:))))
        addSubview(outside)

        var config = UIButton.Configuration.plain()
        config.title = String(localized: "Export speed-test diagnostics", table: "SpeedTest")
        config.image = UIImage(systemName: "square.and.arrow.up")
        config.imagePadding = 12
        config.contentInsets = NSDirectionalEdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
        config.titleLineBreakMode = .byWordWrapping
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .body)
            return attributes
        }
        card.configuration = config
        card.titleLabel?.adjustsFontForContentSizeCategory = true
        card.backgroundColor = .systemBackground // opaque in light and dark modes
        card.layer.cornerRadius = 14
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.18
        card.layer.shadowRadius = 12
        card.layer.shadowOffset = CGSize(width: 0, height: 4)
        card.accessibilityIdentifier = "speedtest-export-diagnostics"
        card.addTarget(self, action: #selector(exportTapped), for: .touchUpInside)
        addSubview(card)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let anchor, anchor.window === window else { dismiss(); return }
        let source = anchor.convert(anchor.bounds, to: self)
        guard bounds.intersects(source) else { dismiss(); return }
        let available = bounds.inset(by: safeAreaInsets).insetBy(dx: 12, dy: 12)
        guard available.width > 0, available.height > 0 else { dismiss(); return }
        let size = card.sizeThatFits(CGSize(width: min(320, available.width), height: available.height))
        card.frame = SpeedTestMenuLayout.frame(anchor: source, available: available,
            size: CGSize(width: min(320, available.width), height: max(52, size.height)))
        card.layer.shadowPath = UIBezierPath(roundedRect: card.bounds, cornerRadius: 14).cgPath
    }

    @objc private func close() { dismiss() }
    @objc private func outsidePan(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { dismiss() }
    }
    @objc private func exportTapped() {
        dismiss()
        export()
    }
    override func accessibilityPerformEscape() -> Bool { dismiss(); return true }
    func dismiss() {
        guard superview != nil else { return }
        removeFromSuperview()
        if Self.active === self { Self.active = nil }
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }
}
