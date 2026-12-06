// Foundation-only fixture template. The Python runner injects unchanged source
// declarations. No app startup, persistence, Combine, UIKit, Keychain or transport.
// QuotaStore is a thin fake container with REAL read/fence/expiry methods, NOT a
// replica refresh state machine. Actual fetch merge/observation wiring is STATIC
// contract coverage only. Runtime scenarios below are unexecuted without swiftc.
import Foundation

#if os(Linux)
// Linux Foundation lacks Apple's localized initializer. Wording only is faked;
// every injected production declaration remains unchanged.
extension String { init(localized value: String) { self = value } }
#endif
func AppLocalized(_ text: String) -> String { text }

/*@@PURE@@*/

enum QuotaObservationSink {
    /*@@REQUEST@@*/
}

@propertyWrapper struct Published<Value> {
    private var value: Value
    private(set) var writes = 0
    init(wrappedValue: Value) { value = wrappedValue }
    init() where Value: ExpressibleByNilLiteral { value = nil }
    var wrappedValue: Value {
        get { value }
        set { value = newValue; writes += 1 }
    }
}

// Config/entry fakes deliberately have no credential or availability resolver.
struct ProviderInstance {
    enum ProviderType: String { case openAI, anthropic }
    enum CredentialType { case apiKey, oauth }
    var id: String
    var label = "fixture"
    var isEnabled = true
    var providerType: ProviderType = .openAI
    var credentialType: CredentialType = .apiKey
    var customBaseURL: String? = "https://fixture.invalid"
    var effectiveCustomBaseURL: String? { customBaseURL }
    var isOpenCodeChannel = false
}
struct FixtureModel { var id: String }
struct ModelEntry {
    var id: String
    var providerInstanceId: String
    var baseModel: FixtureModel
    var isHidden = false
    var model: FixtureModel { baseModel }
}
enum FixtureSource {
    case directEntry(String, String)
    case group(String, String)
}
struct FixtureBinding { var primarySource: FixtureSource }
struct FixtureGroup { var memberEntryIds: [String] }

@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var instances: [ProviderInstance] = []
    var modelEntries: [ModelEntry] = []
    var sessionBindings: [String: FixtureBinding] = [:]
    var groups: [String: FixtureGroup] = [:]
    var defaultPrimaryGroupId: String?
    func instance(for id: String) -> ProviderInstance? { instances.first { $0.id == id } }
    func entry(for id: String) -> ModelEntry? { modelEntries.first { $0.id == id } }
    func binding(for id: String) -> FixtureBinding? { sessionBindings[id] }
    func group(for id: String) -> FixtureGroup? { groups[id] }
}

// This suite exercises generic providers. Native票据行为由独立原生余额回归
// 注入真实实现；这里拒绝任何意外进入原生分支，不能假装它已获验证。
struct FixtureNativeObservation {}

@MainActor final class QuotaStore {
    static let shared = QuotaStore()
    var nativeObservations: [String: FixtureNativeObservation] = [:]
    private func nativeObservationIsCurrent(_ ticket: FixtureNativeObservation) -> Bool {
        preconditionFailure("native observation needs the native-composer-credits suite")
    }
    var pools: [QuotaPoolKey: QuotaPool] = [:]
    var bindings: [QuotaPoolBinding] = []
    var instanceSubjects: [String: QuotaSubjectID] = [:]
    var validatedStamps: [String: UInt64] = [:]
    var validatedDescriptors: [String: QuotaInstanceDescriptor] = [:]
    var subjectEpochs: [QuotaSubjectID: UInt64] = [:]
    let freshnessPolicy = QuotaFreshnessPolicy()
    let thresholds = QuotaThresholds()
    var loadCalls = 0
    var networkTriggerCalls = 0
    // Boundary fake: no persisted state and no startup side effects.
    func ensureLoaded() { loadCalls += 1 }
    func refreshIfDue(instanceId: String, reason: String) { networkTriggerCalls += 1 }
    func beginWatching(instanceId: String, reason: String) { networkTriggerCalls += 1 }
    func acceptsFlight(stamp: UInt64, subject: QuotaSubjectID, epoch: UInt64,
                       descriptor: QuotaInstanceDescriptor) -> Bool {
        fetchIsCurrent(instanceId: descriptor.instanceId, stamp: stamp,
            flightKey: FlightKey(subjectId: subject, epoch: epoch), descriptor: descriptor)
    }
    func reset() {
        pools = [:]; bindings = []; instanceSubjects = [:]
        validatedStamps = [:]; validatedDescriptors = [:]; subjectEpochs = [:]
        nativeObservations = [:]
        loadCalls = 0; networkTriggerCalls = 0
    }
    /*@@STORE@@*/
}

@MainActor final class AIChatViewModel {
    var contextUsage: ContextUsage?
    var contextUsageHintGeneration = 900
    var composerQuotaExpiryTask: Task<Void, Never>?
    var sessionId: String? = "session"
    var cachedSessionModelId = ""
    var resolverCalls = 0
    var hintWrites: Int { _contextUsageHint.writes }
    func resolveCurrentEntry() -> ModelEntry? { resolverCalls += 1; return nil }
    deinit { composerQuotaExpiryTask?.cancel() }
    /*@@VM@@*/
}

// Deterministically suspend a simulated result; do NOT reproduce production
// refresh/merge logic. Only the extracted real fetchIsCurrent predicate is run
// when this boundary resumes. Full post-await merge ordering is static coverage.
@MainActor final class PendingResult {
    private var continuation: CheckedContinuation<Void, Never>?
    var suspended: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func finish() { continuation?.resume(); continuation = nil }
}

struct RegressionFailure: Error, CustomStringConvertible {
    let description: String
}

@main struct ComposerQuotaRefreshRegression {
    @MainActor static var passed = 0
    @MainActor static var failed = 0
    static let instanceId = "fixture-instance"
    static let subject = QuotaSubjectID(vendor: .codexSubscription, accountKey: "fixture-only")
    static let poolKey = QuotaPoolKey(rawValue: "fixture-pool")
    static let fixedNow = Date(timeIntervalSince1970: 2_000_000_000)
    static let provenance = QuotaProvenance(source: .officialQuery, confidence: .documented,
                                          adapterId: "fixture")

    static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw RegressionFailure(description: message) }
    }
    static func close(_ actual: Date?, _ expected: Date) -> Bool {
        actual.map { abs($0.timeIntervalSince(expected)) < 0.0001 } ?? false
    }
    static func balance(now: Date = Date(), age: TimeInterval = 0,
                        remaining: Decimal = 12) -> QuotaPool {
        QuotaPool(id: poolKey, subjectId: subject, kind: .prepaidBalance,
            unit: .currency(code: "USD"), vendorLabel: nil,
            amounts: QuotaAmounts(remaining: remaining), windows: [], verdict: nil,
            unlimited: false, provenance: provenance, observedAt: now.addingTimeInterval(-age))
    }
    static func window(_ id: String, now: Date = fixedNow, age: TimeInterval = 0,
                       reset: TimeInterval? = nil, fraction: Decimal = 0.2) -> QuotaWindow {
        QuotaWindow(id: id, duration: 3600, isRolling: true, reportedUsedFraction: fraction,
            resetsAt: reset.map { now.addingTimeInterval($0) },
            observedAt: now.addingTimeInterval(-age), provenance: provenance)
    }
    static func windowPool(_ windows: [QuotaWindow], now: Date = fixedNow) -> QuotaPool {
        QuotaPool(id: poolKey, subjectId: subject, kind: .usageWindow, unit: .percentOnly,
            vendorLabel: nil, amounts: nil, windows: windows, verdict: nil,
            unlimited: false, provenance: provenance, observedAt: now)
    }
    @MainActor static func setup(pool: QuotaPool? = nil) -> AIChatViewModel {
        let config = ProviderConfigStore.shared
        config.instances = [ProviderInstance(id: instanceId)]
        config.modelEntries = [ModelEntry(id: "entry", providerInstanceId: instanceId,
                                         baseModel: FixtureModel(id: "model"))]
        config.sessionBindings = ["session": FixtureBinding(primarySource: .directEntry("entry", "model"))]
        config.groups = [:]; config.defaultPrimaryGroupId = nil
        let store = QuotaStore.shared
        store.reset()
        store.instanceSubjects[instanceId] = subject
        store.validatedStamps[instanceId] = ProviderCredentialCache.shared.cheapCredentialStamp(for: instanceId)
        store.validatedDescriptors[instanceId] = QuotaStore.descriptor(for: config.instances[0])
        if let pool { install(pool) }
        let vm = AIChatViewModel()
        vm.contextUsage = ContextUsage(usedTokens: 620, windowTokens: 1000)
        return vm
    }
    @MainActor static func install(_ pool: QuotaPool) {
        QuotaStore.shared.pools[pool.id] = pool
        QuotaStore.shared.bindings = [QuotaPoolBinding(poolKey: pool.id,
            target: .model(key: "model"), evidence: .explicitUpstream)]
    }
    @MainActor static func announce(_ vm: AIChatViewModel, generation: Int = 41) {
        vm.contextUsageHint = ContextUsageHint.make(usage: vm.contextUsage!, generation: generation,
                                                  quota: vm.composerQuotaPart())
    }
    @MainActor static func run(_ name: String, _ body: () async throws -> Void) async {
        do { try await body(); passed += 1; print("PASS runtime: \(name)") }
        catch { failed += 1; print("FAIL runtime: \(name): \(error)") }
    }

    @MainActor static func nilNeverAnnounces() async throws {
        let vm = setup(pool: balance())
        vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint == nil, "nil hint must stay nil despite quota and usage")
        try expect(vm.contextUsageHintGeneration == 900, "refresh advanced announcement counter")
        try expect(QuotaStore.shared.loadCalls == 0, "nil refresh unexpectedly looked up quota")
    }
    @MainActor static func nilCancelsPendingExpiry() async throws {
        let vm = setup()
        let expiry = Task<Void, Never> { @MainActor in
            do { try await Task.sleep(nanoseconds: 9_000_000_000) } catch { return }
        }
        vm.composerQuotaExpiryTask = expiry
        vm.refreshComposerQuotaHint()
        try expect(expiry.isCancelled && vm.composerQuotaExpiryTask == nil, "nil did not retire task")
    }
    @MainActor static func lateQuotaSameGeneration() async throws {
        let vm = setup(); announce(vm)
        try expect(vm.contextUsageHint?.pages.count == 1, "setup unexpectedly has quota")
        install(balance()); vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint?.pages.count == 2, "late quota did not add page")
        try expect(vm.contextUsageHint?.generation == 41 && vm.contextUsageHintGeneration == 900,
                   "late quota changed request identity")
        vm.contextUsageHint = nil
    }
    @MainActor static func quotaUpdateSameGeneration() async throws {
        let vm = setup(pool: balance(remaining: 12)); announce(vm)
        let before = vm.contextUsageHint!
        install(balance(remaining: 2)); vm.refreshComposerQuotaHint()
        let after = vm.contextUsageHint!
        try expect(before.pages[1] != after.pages[1], "balance amount did not change")
        try expect(before.pages[0] == after.pages[0] && after.generation == 41,
                   "quota update changed context page or generation")
        vm.contextUsageHint = nil
    }
    @MainActor static func quotaRemovalSameGeneration() async throws {
        let vm = setup(pool: balance()); announce(vm)
        QuotaStore.shared.pools = [:]; vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint?.pages.count == 1 && vm.contextUsageHint?.quotaHighlight == nil,
                   "removed quota retained stale page")
        try expect(vm.contextUsageHint?.generation == 41, "removal re-announced hint")
        try expect(vm.composerQuotaExpiryTask == nil, "removal left expiry task")
    }
    @MainActor static func missingUsageRetiresHint() async throws {
        let vm = setup(pool: balance()); announce(vm)
        let old = vm.composerQuotaExpiryTask
        vm.contextUsage = nil; vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint == nil && vm.composerQuotaExpiryTask == nil,
                   "unknown usage retained visible hint or timer")
        try expect(old?.isCancelled == true, "unknown usage failed to cancel old timer")
    }
    @MainActor static func equalRefreshDoesNotPublish() async throws {
        let vm = setup(pool: balance()); announce(vm)
        let writes = vm.hintWrites
        vm.refreshComposerQuotaHint(); vm.refreshComposerQuotaHint()
        try expect(vm.hintWrites == writes, "equal refresh republished hint")
        vm.contextUsageHint = nil
    }
    @MainActor static func refreshUsesCurrentUsage() async throws {
        let vm = setup(); announce(vm)
        vm.contextUsage = ContextUsage(usedTokens: 850, windowTokens: 1000)
        vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint?.tier == .critical && vm.contextUsageHint?.generation == 41,
                   "refresh failed to read committed usage without re-announcing")
    }
    @MainActor static func boundGroupUsesResolvedEntry() async throws {
        let vm = setup()
        ProviderConfigStore.shared.sessionBindings["session"] = FixtureBinding(primarySource: .group("g", "entry"))
        try expect(vm.composerQuotaEntry()?.id == "entry", "resolved group binding ignored")
        ProviderConfigStore.shared.modelEntries[0].isHidden = true
        try expect(vm.composerQuotaEntry() == nil, "hidden bound entry leaked quota")
    }
    @MainActor static func ambiguousLegacyFailsClosed() async throws {
        let vm = setup(); vm.sessionId = nil; vm.cachedSessionModelId = "model"
        ProviderConfigStore.shared.instances.append(ProviderInstance(id: "other"))
        ProviderConfigStore.shared.modelEntries.append(ModelEntry(id: "other-entry",
            providerInstanceId: "other", baseModel: FixtureModel(id: "model")))
        try expect(vm.composerQuotaEntry() == nil, "ambiguous account guessed")
        ProviderConfigStore.shared.modelEntries[1].isHidden = true
        try expect(vm.composerQuotaEntry()?.id == "entry", "unique usable legacy match missing")
    }
    @MainActor static func defaultGroupMustBeUnambiguous() async throws {
        let vm = setup(); vm.sessionId = nil
        let config = ProviderConfigStore.shared
        config.defaultPrimaryGroupId = "g"
        config.groups["g"] = FixtureGroup(memberEntryIds: ["entry"])
        try expect(vm.composerQuotaEntry()?.id == "entry", "singleton default missing")
        config.modelEntries.append(ModelEntry(id: "second", providerInstanceId: instanceId,
                                              baseModel: FixtureModel(id: "second-model")))
        config.groups["g"] = FixtureGroup(memberEntryIds: ["entry", "second"])
        try expect(vm.composerQuotaEntry() == nil, "multi-member group guessed fallback")
        config.instances[0].isEnabled = false
        try expect(vm.composerQuotaEntry() == nil, "disabled provider remained usable")
    }
    @MainActor static func invalidBindingDoesNotFallback() async throws {
        let vm = setup()
        let config = ProviderConfigStore.shared
        config.sessionBindings["session"] = FixtureBinding(primarySource: .directEntry("deleted", "model"))
        config.defaultPrimaryGroupId = "g"; config.groups["g"] = FixtureGroup(memberEntryIds: ["entry"])
        try expect(vm.composerQuotaEntry() == nil, "invalid bound account fell through to default")
    }
    @MainActor static func hotEpochRejectsBeforeNotification() async throws {
        let vm = setup(pool: balance()); announce(vm)
        let cache = ProviderCredentialCache.shared
        cache.markCredentialChanged(instanceId) // no authRevision/event/refresh involved
        let view = QuotaStore.shared.modelView(instanceId: instanceId, modelId: "model")
        try expect(view.bound.isEmpty, "hot read exposed prior account before notification")
        vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint?.pages.count == 1 && vm.contextUsageHint?.generation == 41,
                   "identity mutation retained old quota or advanced generation")
        try expect(vm.composerQuotaExpiryTask == nil, "old identity retained expiry")
    }
    @MainActor static func unvalidatedPersistedMappingHidden() async throws {
        _ = setup(pool: balance())
        QuotaStore.shared.validatedStamps[instanceId] = nil
        let view = QuotaStore.shared.modelView(instanceId: instanceId, modelId: "model")
        try expect(view.bound.isEmpty, "persisted mapping treated as validated credential")
    }
    @MainActor static func cacheClearIsNotIdentityChange() async throws {
        let vm = setup(pool: balance()); announce(vm)
        let cache = ProviderCredentialCache.shared
        let stamp = cache.cheapCredentialStamp(for: instanceId)
        cache.invalidate(instanceId); cache.invalidateAll()
        try expect(cache.cheapCredentialStamp(for: instanceId) == stamp, "TTL/cache clear bumped identity")
        vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint?.pages.count == 2, "foreground cache clear hid valid quota")
        vm.contextUsageHint = nil
    }
    @MainActor static func pendingOldCredentialRejected() async throws {
        _ = setup(pool: balance())
        let store = QuotaStore.shared
        let stamp = ProviderCredentialCache.shared.cheapCredentialStamp(for: instanceId)
        let d = QuotaStore.descriptor(for: ProviderConfigStore.shared.instances[0])
        let gate = PendingResult()
        let pending = Task { @MainActor in
            await gate.wait()
            return store.acceptsFlight(stamp: stamp, subject: subject, epoch: 0, descriptor: d)
        }
        while !gate.suspended { await Task.yield() }
        ProviderCredentialCache.shared.markCredentialChanged(instanceId)
        gate.finish()
        let accepted = await pending.value
        try expect(!accepted, "late result of old credential accepted")
    }
    @MainActor static func pendingReattachedSubjectEpochRejected() async throws {
        _ = setup(pool: balance())
        let store = QuotaStore.shared
        let stamp = ProviderCredentialCache.shared.cheapCredentialStamp(for: instanceId)
        let d = QuotaStore.descriptor(for: ProviderConfigStore.shared.instances[0])
        try expect(store.acceptsFlight(stamp: stamp, subject: subject, epoch: 0, descriptor: d),
                   "valid flight rejected")
        // Fixture sets the new epoch; real removeInstance epoch advance is STATIC coverage.
        let gate = PendingResult()
        let pending = Task { @MainActor in
            await gate.wait()
            return store.acceptsFlight(stamp: stamp, subject: subject, epoch: 0, descriptor: d)
        }
        while !gate.suspended { await Task.yield() }
        store.subjectEpochs[subject] = 1
        gate.finish()
        let oldAccepted = await pending.value
        try expect(!oldAccepted, "reattached stable subject reused old pending work")
        try expect(store.acceptsFlight(stamp: stamp, subject: subject, epoch: 1, descriptor: d),
                   "current reattached subject rejected")
    }
    @MainActor static func pendingConfigAndMappingRejected() async throws {
        _ = setup(pool: balance())
        let store = QuotaStore.shared, config = ProviderConfigStore.shared
        let stamp = ProviderCredentialCache.shared.cheapCredentialStamp(for: instanceId)
        let d = QuotaStore.descriptor(for: config.instances[0])
        func accepts() -> Bool { store.acceptsFlight(stamp: stamp, subject: subject, epoch: 0, descriptor: d) }
        config.instances[0].isEnabled = false
        try expect(!accepts(), "disabled instance accepted late result")
        config.instances[0].isEnabled = true; config.instances[0].customBaseURL = "https://changed.invalid"
        try expect(!accepts(), "changed descriptor accepted late result")
        config.instances[0].customBaseURL = "https://fixture.invalid"; store.instanceSubjects[instanceId] = nil
        try expect(!accepts(), "detached instance accepted late result")
        store.instanceSubjects[instanceId] = subject; store.validatedStamps[instanceId] = nil
        try expect(!accepts(), "unvalidated instance accepted late result")
        store.validatedStamps[instanceId] = stamp; config.instances = []
        try expect(!accepts(), "deleted config accepted late result")
    }
    @MainActor static func credentialFenceMatrix() async throws {
        try expect(!QuotaCredentialFence.accepts(validated: nil, current: 0), "nil epoch accepted as zero")
        try expect(QuotaCredentialFence.accepts(validated: 0, current: 0), "validated initial epoch rejected")
        try expect(!QuotaCredentialFence.accepts(validated: 7, current: 8), "different epochs accepted")
        try expect(QuotaCredentialFence.accepts(validated: UInt64.max, current: UInt64.max), "large equal epochs rejected")
    }
    @MainActor static func amountFreshnessBoundary() async throws {
        let policy = QuotaFreshnessPolicy()
        let p = balance(now: fixedNow, age: policy.activeAmountsStale)
        try expect(policy.freshness(ofAmountsIn: p, now: fixedNow) == .stale, "6h inclusive age hidden early")
        try expect(policy.freshness(ofAmountsIn: p, now: fixedNow.addingTimeInterval(0.01)) == .expired,
                   "post-6h amount remained visible")
    }
    @MainActor static func windowFreshnessAndResetBoundary() async throws {
        let policy = QuotaFreshnessPolicy()
        let ageBoundary = window("age", age: policy.activeWindowStale)
        try expect(policy.freshness(of: ageBoundary, now: fixedNow) == .stale, "1h inclusive age hidden early")
        try expect(policy.freshness(of: ageBoundary, now: fixedNow.addingTimeInterval(0.01)) == .expired,
                   "post-1h window remained visible")
        let reset = window("reset", reset: 0)
        try expect(policy.freshness(of: reset, now: fixedNow) == .expired, "reset instant not exclusive")
        try expect(policy.freshness(of: reset, now: fixedNow.addingTimeInterval(-0.001)) == .fresh,
                   "window hidden before reset")
    }
    @MainActor static func nextAmountExpiryIncludesEpsilon() async throws {
        let policy = QuotaFreshnessPolicy()
        let p = balance(now: fixedNow, age: policy.activeAmountsStale)
        try expect(close(QuotaStore.nextExpiry(in: [p], now: fixedNow, freshness: policy),
                         fixedNow.addingTimeInterval(0.01)), "inclusive boundary deadline not after boundary")
        try expect(QuotaStore.nextExpiry(in: [p], now: fixedNow.addingTimeInterval(0.02), freshness: policy) == nil,
                   "expired amount rescheduled forever")
        try expect(QuotaStore.nextExpiry(in: [], now: fixedNow, freshness: policy) == nil,
                   "empty pools created deadline")
    }
    @MainActor static func nextWindowExpiryChoosesEarliest() async throws {
        let policy = QuotaFreshnessPolicy()
        let p = windowPool([window("reset", reset: 20), window("age", age: 3590),
                            window("already-expired", reset: -1)])
        try expect(close(QuotaStore.nextExpiry(in: [p], now: fixedNow, freshness: policy),
                         fixedNow.addingTimeInterval(10.01)), "window deadline ignored age minimum")
        let resetFirst = windowPool([window("reset", reset: 5)])
        try expect(close(QuotaStore.nextExpiry(in: [resetFirst], now: fixedNow, freshness: policy),
                         fixedNow.addingTimeInterval(5.01)), "window deadline ignored reset minimum")
        let mixed = [balance(now: fixedNow, age: policy.activeAmountsStale - 2), resetFirst]
        try expect(close(QuotaStore.nextExpiry(in: mixed, now: fixedNow, freshness: policy),
                         fixedNow.addingTimeInterval(2.01)), "cross-pool earliest boundary ignored")
    }
    @MainActor static func nextModelExpiryUsesOnlyApplicablePools() async throws {
        _ = setup(pool: balance(now: fixedNow))
        let store = QuotaStore.shared
        var unrelated = balance(now: fixedNow, age: 21599)
        unrelated.id = QuotaPoolKey(rawValue: "unrelated")
        store.pools[unrelated.id] = unrelated
        store.bindings.append(QuotaPoolBinding(poolKey: unrelated.id,
            target: .model(key: "different-model"), evidence: .explicitUpstream))
        try expect(close(store.nextModelViewExpiry(instanceId: instanceId, modelId: "model", now: fixedNow),
                         fixedNow.addingTimeInterval(21600.01)), "unrelated pool advanced model expiry")
        try expect(store.nextModelViewExpiry(instanceId: instanceId, modelId: "absent", now: fixedNow) == nil,
                   "unbound model created expiry")
        store.validatedStamps[instanceId] = nil
        try expect(store.nextModelViewExpiry(instanceId: instanceId, modelId: "model", now: fixedNow) == nil,
                   "unvalidated identity created expiry")
    }
    @MainActor static func expiredQuotaRefreshDropsPage() async throws {
        let vm = setup(pool: balance()); announce(vm)
        install(balance(age: 21601)); vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint?.pages.count == 1 && vm.contextUsageHint?.generation == 41,
                   "overdue foreground refresh did not drop expired quota")
        try expect(vm.composerQuotaExpiryTask == nil, "expired quota kept scheduling")
    }
    @MainActor static func expiredWindowsFilteredFromFigure() async throws {
        let p = windowPool([window("live-a", reset: 100), window("live-b", reset: 200),
                            window("expired-reset", reset: 0), window("expired-age", age: 3601)])
        let figure = QuotaComposerHintRules.windowsFigure(p, now: fixedNow)
        try expect(figure?.contains("live-a") == true && figure?.contains("live-b") == true,
                   "live windows missing")
        try expect(figure?.contains("expired") == false, "expired window leaked into quota figure")
    }
    @MainActor static func refreshDoesNotTriggerCredentialOrNetwork() async throws {
        let vm = setup(pool: balance()); announce(vm)
        let cache = ProviderCredentialCache.shared
        cache.invalidateAll()
        var probes = 0
        _ = cache.value(for: "probe-sentinel") { probes += 1; return true }
        vm.refreshComposerQuotaHint()
        _ = cache.value(for: "probe-sentinel") { probes += 1; return false }
        try expect(probes == 1, "refresh cleared credential cache")
        try expect(vm.resolverCalls == 0 && QuotaStore.shared.networkTriggerCalls == 0,
                   "display refresh called routing/network trigger")
        // Stronger guarantee: fake config/provider expose NO credential methods;
        // accidental direct Keychain calls cannot compile in this harness.
        vm.contextUsageHint = nil
    }
    @MainActor static func scheduleReplacementCancelsOldTask() async throws {
        let vm = setup(pool: balance()); announce(vm)
        guard let first = vm.composerQuotaExpiryTask else {
            throw RegressionFailure(description: "future expiry not scheduled")
        }
        vm.scheduleComposerQuotaExpiry()
        try expect(first.isCancelled && vm.composerQuotaExpiryTask != nil, "schedule did not replace task")
        let second = vm.composerQuotaExpiryTask!
        vm.contextUsageHint = nil
        try expect(second.isCancelled && vm.composerQuotaExpiryTask == nil,
                   "production didSet did not cancel on removal")
    }
    @MainActor static func expiryCallbackRefreshesRealHint() async throws {
        // One short real wait: no production clock/sleep rewriting. The quota
        // expires shortly after the initial render; leave headroom for CI load.
        let vm = setup(pool: balance(age: 21599.5)); announce(vm)
        try expect(vm.contextUsageHint?.pages.count == 2, "near-boundary quota missing")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try expect(vm.contextUsageHint?.pages.count == 1 && vm.contextUsageHint?.generation == 41,
                   "production expiry callback failed to refresh same generation")
        try expect(vm.composerQuotaExpiryTask == nil, "expired callback rearmed")
    }

    @MainActor static func globalSyncRevokesEpochZeroReaders() async throws {
        let vm = setup(pool: balance()); announce(vm)
        let cache = ProviderCredentialCache.shared
        let zeroId = "never-written-sync-reader"
        let before = cache.cheapCredentialStamp(for: zeroId)
        let validated = cache.cheapCredentialStamp(for: instanceId)
        cache.markAllCredentialsChanged()
        try expect(cache.cheapCredentialStamp(for: zeroId) == before &+ 1,
                   "global sync failed to revoke read-only initial epoch")
        try expect(cache.cheapCredentialStamp(for: instanceId) == validated &+ 1,
                   "global sync failed to revoke validated quota epoch")
        vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint?.pages.count == 1 && vm.contextUsageHint?.generation == 41,
                   "sync revocation retained account quota")
    }
    @MainActor static func requestEpochStableAndRotated() async throws {
        let cache = ProviderCredentialCache.shared
        let id = "request-epoch-fixture"
        let stableStamp = cache.cheapCredentialStamp(for: id)
        var calls = 0
        let stable = try await QuotaObservationSink.credentialForRequest(instanceId: id) {
            calls += 1; return "fixture-token"
        }
        try expect(calls == 1 && stable.stamp == stableStamp, "stable acquisition retried or wrong epoch")
        calls = 0
        let rotated = try await QuotaObservationSink.credentialForRequest(instanceId: id) {
            calls += 1
            if calls == 1 { cache.markCredentialChanged(id) }
            return "fixture-token-\(calls)"
        }
        try expect(calls == 2 && rotated.token == "fixture-token-2"
                   && rotated.stamp == cache.cheapCredentialStamp(for: id),
                   "rotation failed to reacquire credential under new epoch")
    }
    @MainActor static func requestUnstableEpochDropsObservation() async throws {
        let cache = ProviderCredentialCache.shared
        let id = "unstable-request-fixture"
        var calls = 0
        let result = try await QuotaObservationSink.credentialForRequest(instanceId: id) {
            calls += 1; cache.markCredentialChanged(id); return "fixture-token"
        }
        try expect(calls == 2 && result.stamp == nil, "unstable credential relabeled with current epoch")
        calls = 0
        let unbound = try await QuotaObservationSink.credentialForRequest(instanceId: nil) {
            calls += 1; return "fixture-token"
        }
        try expect(calls == 1 && unbound.stamp == nil, "unbound request got invented identity")
    }

    @MainActor static func descriptorMutationFailsHotReadWithoutEpochChange() async throws {
        let vm = setup(pool: balance()); announce(vm)
        let store = QuotaStore.shared, config = ProviderConfigStore.shared
        let cache = ProviderCredentialCache.shared
        let stamp = cache.cheapCredentialStamp(for: instanceId)
        let original = config.instances[0]
        func hidden() -> Bool {
            store.modelView(instanceId: instanceId, modelId: "model").bound.isEmpty
        }
        config.instances[0].customBaseURL = "https://changed.invalid"
        try expect(hidden(), "same-instance endpoint change exposed old balance")
        try expect(cache.cheapCredentialStamp(for: instanceId) == stamp, "test unexpectedly changed credential epoch")
        store.validatedStamps[instanceId] = stamp
        try expect(hidden(), "stamp-only revalidation bypassed descriptor fence")
        vm.refreshComposerQuotaHint()
        try expect(vm.contextUsageHint?.pages.count == 1 && vm.contextUsageHint?.generation == 41,
                   "descriptor change retained quota or re-announced generation")
        config.instances[0] = original
        config.instances[0].providerType = .anthropic
        try expect(hidden(), "same-instance provider kind change exposed old balance")
        config.instances[0] = original
        config.instances[0].credentialType = .oauth
        try expect(hidden(), "same-instance credential kind change exposed old balance")
        config.instances[0] = original
        store.validatedDescriptors[instanceId] = nil
        try expect(hidden(), "missing descriptor treated as validated")
        store.validatedDescriptors[instanceId] = QuotaStore.descriptor(for: config.instances[0])
        try expect(!hidden(), "matching restored descriptor incorrectly rejected")
        vm.contextUsageHint = nil
    }

    @MainActor static func main() async {
        await run("nil never announces", nilNeverAnnounces)
        await run("nil cancels expiry", nilCancelsPendingExpiry)
        await run("late quota keeps generation", lateQuotaSameGeneration)
        await run("quota update keeps generation", quotaUpdateSameGeneration)
        await run("quota removal keeps generation", quotaRemovalSameGeneration)
        await run("unknown usage retires hint", missingUsageRetiresHint)
        await run("equal refresh does not publish", equalRefreshDoesNotPublish)
        await run("refresh reads committed usage", refreshUsesCurrentUsage)
        await run("bound group resolved entry", boundGroupUsesResolvedEntry)
        await run("ambiguous legacy fails closed", ambiguousLegacyFailsClosed)
        await run("default group must be unambiguous", defaultGroupMustBeUnambiguous)
        await run("invalid binding never falls back", invalidBindingDoesNotFallback)
        await run("hot epoch rejects before notification", hotEpochRejectsBeforeNotification)
        await run("descriptor mutation rejects hot read without epoch change", descriptorMutationFailsHotReadWithoutEpochChange)
        await run("persisted mapping requires validation", unvalidatedPersistedMappingHidden)
        await run("cache clear is not identity change", cacheClearIsNotIdentityChange)
        await run("pending old credential rejected", pendingOldCredentialRejected)
        await run("pending reused subject epoch rejected", pendingReattachedSubjectEpochRejected)
        await run("pending config and mapping rejected", pendingConfigAndMappingRejected)
        await run("credential fence matrix", credentialFenceMatrix)
        await run("amount freshness boundary", amountFreshnessBoundary)
        await run("window freshness reset boundary", windowFreshnessAndResetBoundary)
        await run("next amount expiry epsilon", nextAmountExpiryIncludesEpsilon)
        await run("next window expiry earliest", nextWindowExpiryChoosesEarliest)
        await run("next model expiry applicable pools", nextModelExpiryUsesOnlyApplicablePools)
        await run("expired quota removes page", expiredQuotaRefreshDropsPage)
        await run("expired windows excluded from figure", expiredWindowsFilteredFromFigure)
        await run("no credential or network trigger", refreshDoesNotTriggerCredentialOrNetwork)
        await run("schedule replacement cancellation", scheduleReplacementCancelsOldTask)
        await run("production expiry callback", expiryCallbackRefreshesRealHint)
        await run("global sync revokes epoch-zero readers", globalSyncRevokesEpochZeroReaders)
        await run("request epoch stable and rotated", requestEpochStableAndRotated)
        await run("unstable request drops observation", requestUnstableEpochDropsObservation)
        print("SUMMARY runtime: \(passed) PASS, \(failed) FAIL")
        if failed > 0 { exit(1) }
    }
}
