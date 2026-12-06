// Foundation-only extraction template. Only named injection slots are replaced.
// Runtime does NOT run app Combine observers, native HTTP requests, Keychain,
// disk writes, or detail SwiftUI lifecycle. Those paths have STATIC contracts.
// Config container and IO are boundary fakes; credential epochs, native gates,
// parsers, conversion, merge, validation, read and persistence filtering are REAL.
import Foundation
import CoreFoundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/*@@MODELS@@*/
/*@@RULES@@*/
/*@@WB_SUMMARY@@*/
/*@@TRAE_SUMMARY@@*/
/*@@WB_GATE@@*/
/*@@TRAE_GATE@@*/
@MainActor
/*@@CONFIG_GATE@@*/
/*@@DESCRIPTOR@@*/
/*@@DETECTOR@@*/
/*@@CONSOLE_LINK@@*/
/*@@STORE_FILE@@*/
/*@@CACHE@@*/
/*@@FENCE@@*/
/*@@QuotaFormat@@*/
/*@@QuotaPickerHintRules@@*/
/*@@QuotaComposerHintRules@@*/
/*@@QuotaTone@@*/
/*@@QuotaToneRules@@*/
/*@@QuotaLevel@@*/
/*@@QuotaLevelRules@@*/
#if os(Linux)
// Linux Foundation does not provide Apple's localized initializer. Text only
// is faked; production formatting/status/composer rules remain unchanged.
extension String { init(localized value: String) { self = value } }
#endif
func AppLocalized(_ value: String) -> String { value }

// Wire value/error declarations are real; request builders intentionally absent.
enum TraeCheckInProtocol {
    /*@@WIRE_REPLY@@*/
    /*@@WIRE_FAILURE@@*/
    /*@@WIRE_CLASSIFY@@*/
}
// Only the check-in account value is needed by the entitlement engine.
enum TraeCheckInEngine { /*@@TRAE_ACCOUNT@@*/ }
/*@@WB_REGION@@*/
@MainActor
/*@@WB_ENGINE@@*/
@MainActor
/*@@TRAE_ENGINE@@*/

/*@@NATIVE_FENCE@@*/
/*@@TICKET@@*/
@MainActor
/*@@NATIVE_CONFIG@@*/
/*@@FETCH_ERROR@@*/
/*@@NATIVE_ADAPTER@@*/

// Adapter fetch boundary cannot perform IO, even accidentally.
struct QuotaFetchContext { }
struct QuotaFetchOutcome { }
protocol ProviderQuotaAdapter {
    var vendor: QuotaVendor { get }
    var adapterId: String { get }
    func capability(for d: QuotaInstanceDescriptor) -> QuotaCapability
    func fetch(_ ctx: QuotaFetchContext) async throws -> QuotaFetchOutcome
}
struct FixtureLogger { func info(_ message: String) {} }
let logger = FixtureLogger()

struct ProviderInstance {
    enum ProviderType: String { case workBuddyChina, workBuddyAI, trae, traeInternational, openAI, anthropic }
    enum CredentialType: String { case oauth, apiKey }
    var id: String
    var label = "fixture"
    var isEnabled = true
    var providerType: ProviderType = .workBuddyChina
    var credentialType: CredentialType = .oauth
    var customBaseURL: String?
    var effectiveCustomBaseURL: String? { customBaseURL }
    var isOpenCodeChannel = false
    /*@@PROVIDER_CONFIG@@*/
}
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var instances: [ProviderInstance] = [] {
        didSet {
            // Same synchronous boundary as config.didSet; no app observers.
            NativeBalanceConfigurationGate.apply(previous: oldValue, current: instances)
            TraeCheckInConfigurationGate.shared.apply(previous: oldValue.map(\.traeCheckInConfiguration),
                current: instances.map(\.traeCheckInConfiguration), revoke: { _ in })
        }
    }
    func instance(for id: String) -> ProviderInstance? { instances.first { $0.id == id } }
}

// This is NOT a replica native engine or QuotaStore lifecycle. It hosts actual
// production methods over in-memory fields; only loading and notifications are
// faked. No disk/network/Keychain implementation exists in the generated file.
@MainActor final class QuotaStore {
    var subjects: [QuotaSubjectID: QuotaSubject] = [:]
    var pools: [QuotaPoolKey: QuotaPool] = [:]
    var bindings: [QuotaPoolBinding] = []
    var summaries: [String: QuotaSnapshotSummary] = [:]
    var instanceSubjects: [String: QuotaSubjectID] = [:]
    var nativeObservations: [String: NativeBalanceObservation] = [:]
    var validatedStamps: [String: UInt64] = [:]
    var validatedDescriptors: [String: QuotaInstanceDescriptor] = [:]
    var subjectEpochs: [QuotaSubjectID: UInt64] = [:]
    var capabilities: [QuotaCapabilityKey: QuotaCapabilityRecord] = [:]
    let freshnessPolicy = QuotaFreshnessPolicy()
    let thresholds = QuotaThresholds()
    var loadCalls = 0
    var revisions = 0
    func ensureLoaded() { loadCalls += 1 }
    func changed(persist: Bool = true) { revisions += 1 }
    /*@@BEGIN@@*/
    /*@@CURRENT@@*/
    /*@@OBSERVE@@*/
    /*@@INVALIDATE@@*/
    /*@@VIEW@@*/
    /*@@VALIDATED@@*/
    /*@@EXPIRY@@*/
    /*@@NEXT@@*/
    /*@@DESCRIPTOR_MAP@@*/
    /*@@ATTACH@@*/
    /*@@DETACH@@*/
    /*@@REMOVE@@*/
    /*@@NEW_SUBJECT@@*/
    /*@@SUBJECT_ID@@*/
    /*@@SUBJECT@@*/
    /*@@NATIVE_READABLE@@*/
    /*@@POOLS@@*/
    /*@@BINDINGS@@*/
    /*@@SHARING@@*/
    /*@@KIND_ORDER@@*/
}

@MainActor final class PendingObservation {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entry: CheckedContinuation<Bool, Never>?
    private var finished = false
    var suspended: Bool { continuation != nil }
    // Deliberately ignores transport-task cancellation: the real engine must
    // reject a late reply. Completion is latched even before the waiter starts.
    func wait() async {
        precondition(continuation == nil, "one transport waiter per fake boundary")
        guard !finished else { return }
        await withCheckedContinuation {
            continuation = $0
            signalEntry(true)
        }
    }
    func waitUntilSuspended(timeoutNanoseconds: UInt64 = 2_000_000_000) async -> Bool {
        if suspended { return true }
        guard !finished else { return false }
        precondition(entry == nil, "one startup observer per fake boundary")
        let timeout = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: timeoutNanoseconds) }
            catch { return }
            self.signalEntry(false)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { entry = $0 }
    }
    private func signalEntry(_ value: Bool) {
        let observer = entry
        entry = nil
        observer?.resume(returning: value)
    }
    func finish() {
        finished = true
        let waiter = continuation
        continuation = nil
        signalEntry(false)
        waiter?.resume()
    }
}

struct RegressionFailure: Error, CustomStringConvertible {
    let description: String
}
@main struct NativeComposerCreditsRegression {
    @MainActor static var passed = 0
    @MainActor static var failed = 0
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw RegressionFailure(description: message) }
    }
    @MainActor static func run(_ name: String, _ body: () async throws -> Void) async {
        do { try await body(); passed += 1; print("PASS runtime: \(name)") }
        catch { failed += 1; print("FAIL runtime: \(name): \(error)") }
    }
    static func parse(_ body: [String: Any]) throws -> TraeCreditSummary {
        try TraeCreditSummary.parse(.init(status: 200,
            data: JSONSerialization.data(withJSONObject: body)), now: now)
    }
    static func pack(endpoint: Int, limit: Any = 100, used: Any = 25) -> [String: Any] {
        ["entitlement_base_info": ["available_endpoint": endpoint, "product_type": 0,
            "quota": ["credits_limit": limit]], "usage": ["credits_amount": used]]
    }
    @MainActor static func wbRemainingNotReward() async throws {
        let summary = WorkBuddyCreditSummary.parse(["TotalCredits": 41.5,
            "reward": 999, "todayReward": 888, "CreditGroups": [
                ["Kind": "plan_base", "CycleTotalCapacity": 9999,
                 "CycleUsedCapacity": 1, "CycleRemainCapacity": 9998]]])
        try expect(summary.remainingCredits == 41.5, "WB used rewards/category total instead of TotalCredits")
        let snapshot = NativeRemainingQuotaSnapshot.make(vendor: .workBuddy, instanceId: "a",
            remaining: summary.remainingCredits, now: now)
        try expect(snapshot?.pools.first?.amounts?.remaining == Decimal(string: "41.5"), "WB bridge amount")
        try expect(snapshot?.pools.first?.amounts?.used == nil && snapshot?.pools.first?.amounts?.total == nil,
                   "WB invented percent-compatible totals")
    }
    @MainActor static func wbInvalidInputs() async throws {
        let bad: [Any] = [true, NSNumber(value: false), -1, -0.1, Double.nan,
                          Double.infinity, "nan", "inf", NSNull(), ""]
        for value in bad {
            let summary = WorkBuddyCreditSummary.parse(["TotalCredits": value, "reward": 7])
            try expect(summary.remainingCredits == nil, "WB accepted invalid TotalCredits: \(value)")
        }
        try expect(WorkBuddyCreditSummary.parse([:]).remainingCredits == nil, "WB missing balance became zero")
    }
    @MainActor static func wbZeroAndNumericString() async throws {
        try expect(WorkBuddyCreditSummary.parse(["TotalCredits": 0]).remainingCredits == 0, "WB zero missing")
        try expect(WorkBuddyCreditSummary.parse(["TotalCredits": " 1.25 "]).remainingCredits == 1.25,
                   "WB documented numeric strings lost")
    }
    @MainActor static func traeDirectPriority() async throws {
        let summary = try parse(["balance_summary": [["source": 0, "total_balance": 900],
            ["source": 1, "total_balance": 7]], "total_balance": 907,
            "user_entitlement_pack_list": [pack(endpoint: 0), pack(endpoint: 1)]])
        try expect(summary.traeRemainingBalance == .finite(7), "TRAE direct source=1 did not win")
        try expect(summary.reportedCombinedBalance == .finite(907), "combined evidence absent")
    }
    @MainActor static func traeCombinedAndStatusNotBalance() async throws {
        let summary = try parse(["total_balance": 900, "credits": 500, "reward": 22])
        try expect(summary.traeRemainingBalance == nil, "combined/status credits leaked to TRAE")
        do { _ = try parse(["credits": 500]); throw RegressionFailure(description: "status accepted as entitlement") }
        catch is TraeCheckInProtocol.Failure { }
    }
    @MainActor static func traeCompleteFallback() async throws {
        let summary = try parse(["user_entitlement_pack_list": [pack(endpoint: 0),
            pack(endpoint: 1, limit: 40, used: 10)]])
        try expect(summary.traeRemainingBalance == .finite(105), "complete per-endpoint remaining not summed")
    }
    @MainActor static func traeIncompleteFallback() async throws {
        let summary = try parse(["user_entitlement_pack_list": [pack(endpoint: 0),
            pack(endpoint: 1, limit: 40, used: NSNull())]])
        try expect(summary.traeRemainingBalance == nil, "partial endpoint absence treated as zero")
    }
    @MainActor static func traeFirstSourceOnly() async throws {
        let summary = try parse(["balance_summary": [["source": 1, "total_balance": true],
            ["source": 1, "total_balance": 42]], "total_balance": 999])
        try expect(summary.traeRemainingBalance == nil, "invalid first source=1 skipped for later/combined")
    }
    @MainActor static func traeDirectInvalidInputs() async throws {
        for value in [true, -2, "1.5", NSNull()] as [Any] {
            let summary = try parse(["balance_summary": [["source": 1, "total_balance": value]],
                "total_balance": 999])
            try expect(summary.traeRemainingBalance == nil, "invalid direct TRAE amount accepted")
        }
        // JSONSerialization cannot encode NaN/Inf. These enter conversion below;
        // never fabricate a JSON transport response claiming otherwise.
    }
    @MainActor static func traeZeroAndUnlimited() async throws {
        let zero = try parse(["balance_summary": [["source": 1, "total_balance": 0]]])
        let unlimited = try parse(["balance_summary": [["source": 1, "total_balance": -1]]])
        try expect(zero.traeRemainingBalance == .finite(0), "TRAE zero dropped")
        try expect(unlimited.traeRemainingBalance == .unlimited, "TRAE -1 lost")
    }
    @MainActor static func conversionRejectsInvalid() async throws {
        for value in [nil, -2, -0.1, .nan, .infinity, -.infinity] as [Double?] {
            try expect(NativeRemainingQuotaSnapshot.make(vendor: .trae, instanceId: "a",
                remaining: value, now: now) == nil, "invalid bridge amount accepted")
        }
        try expect(NativeRemainingQuotaSnapshot.make(vendor: .deepSeek, instanceId: "a",
            remaining: 3, now: now) == nil, "native converter accepted generic vendor")
    }
    @MainActor static func conversionZeroUnlimitedAndScope() async throws {
        let zero = NativeRemainingQuotaSnapshot.make(vendor: .trae, instanceId: "a", remaining: 0, now: now)!
        let infinity = NativeRemainingQuotaSnapshot.make(vendor: .trae, instanceId: "b", remaining: -1, now: now)!
        try expect(zero.pools.count == 1 && zero.pools[0].amounts?.remaining == 0, "zero not explicit")
        try expect(!zero.pools[0].unlimited && zero.pools[0].kind == .prepaidBalance, "wrong balance kind")
        try expect(infinity.pools[0].unlimited && infinity.pools[0].amounts == nil, "unlimited invented amount")
        try expect(zero.subjectId.accountKey == "instance:a" && infinity.subjectId.accountKey == "instance:b",
                   "native account scope not per-instance")
        try expect(zero.bindings.count == 1 && zero.bindings[0].target == .subject, "not account-wide")
        try expect(zero.pools[0].windows.isEmpty && zero.pools[0].amounts?.total == nil
            && zero.pools[0].amounts?.used == nil, "invented quota windows/percentage")
    }

    @MainActor static func setup(_ kind: ProviderInstance.ProviderType = .workBuddyChina) -> QuotaStore {
        ProviderConfigStore.shared.instances = [ProviderInstance(id: "a", providerType: kind),
                                                ProviderInstance(id: "b", providerType: kind)]
        return QuotaStore()
    }
    @MainActor static func ticket(_ store: QuotaStore, _ id: String = "a") -> NativeBalanceObservation? {
        let instance = ProviderConfigStore.shared.instance(for: id)!
        let fence: NativeBalanceCredentialFence
        if instance.providerType == .trae {
            let generation = TraeCheckInConfigurationGate.shared.generation(for: instance.traeCheckInConfiguration)!
            fence = .trae(TraeCheckInCredentialGate.shared.stamp(id), configuration: generation)
        } else { fence = .workBuddy(WorkBuddyOAuthCredentialGate.shared.stamp(instanceId: id)) }
        return store.beginNativeBalanceObservation(instanceId: id, fence: fence)
    }
    @MainActor static func installed(_ kind: ProviderInstance.ProviderType = .workBuddyChina,
                                    amount: Double = 12) -> QuotaStore {
        let store = setup(kind)
        store.observeNativeBalance(ticket(store)!, remaining: amount)
        return store
    }
    @MainActor static func empty(_ store: QuotaStore, _ id: String = "a") -> Bool {
        store.modelView(instanceId: id, modelId: "model").bound.isEmpty
    }
    @MainActor static func passiveIngestAndModels() async throws {
        let store = installed()
        try expect(!empty(store), "successful WB observation hidden")
        let first = store.modelView(instanceId: "a", modelId: "model")
        let second = store.modelView(instanceId: "a", modelId: "different-model")
        try expect(first.bound.count == 1 && second.bound.map(\.poolKey) == first.bound.map(\.poolKey),
                   "native balance not shared across this instance's models")
        try expect(first.effective == .available && !first.hasModelSpecificPool, "wrong native model scope/status")
    }
    @MainActor static func zeroAndUnlimitedStatus() async throws {
        let zero = installed(amount: 0)
        try expect(zero.modelView(instanceId: "a", modelId: "m").effective == .exhausted, "zero not exhausted")
        let infinity = installed(.trae, amount: -1)
        let view = infinity.modelView(instanceId: "a", modelId: "m")
        try expect(view.effective == .available, "unlimited became unknown/exhausted")
        try expect(view.bound.first?.status.utilization == nil, "unlimited invented utilization")
    }
    @MainActor static func instanceIsolation() async throws {
        let store = installed()
        store.observeNativeBalance(ticket(store, "b")!, remaining: 99)
        let a = store.modelView(instanceId: "a", modelId: "m")
        let b = store.modelView(instanceId: "b", modelId: "m")
        try expect(a.subjectId != b.subjectId && a.bound[0].poolKey != b.bound[0].poolKey, "instances merged")
        WorkBuddyOAuthCredentialGate.shared.invalidate(instanceId: "a")
        try expect(empty(store) && !empty(store, "b"), "native revocation crossed instance boundary")
    }
    @MainActor static func genericEpochRevokesNative() async throws {
        let store = installed()
        ProviderCredentialCache.shared.markCredentialChanged("a")
        try expect(empty(store), "generic credential epoch failed to revoke native read before notification")
    }
    @MainActor static func wbNativeGateRevokesRead() async throws {
        let store = installed()
        WorkBuddyOAuthCredentialGate.shared.invalidate(instanceId: "a")
        try expect(empty(store), "WB native revocation failed before observer cleanup")
    }
    @MainActor static func traeNativeGateRevokesRead() async throws {
        let store = installed(.trae)
        TraeCheckInCredentialGate.shared.invalidate("a")
        try expect(empty(store), "TRAE native revocation failed before observer cleanup")
    }
    @MainActor static func configABATransitions() async throws {
        // Every transition goes through the extracted synchronous config gate;
        // restoring the same descriptor must NOT revive a previous observation.
        for transition in 0..<6 {
            let store = installed()
            let original = ProviderConfigStore.shared.instances
            var changed = original
            switch transition {
            case 0: changed[0].isEnabled = false
            case 1: changed[0].providerType = .workBuddyAI
            case 2: changed[0].credentialType = .apiKey
            case 3: changed[0].customBaseURL = "https://relay.invalid"
            case 4: changed.removeFirst()
            default: changed[0].providerType = .openAI
            }
            ProviderConfigStore.shared.instances = changed
            try expect(empty(store), "invalid config still reads native observation")
            ProviderConfigStore.shared.instances = original
            try expect(empty(store), "config ABA revived native observation: \(transition)")
        }
    }
    @MainActor static func oldTicketAfterNativeRotation() async throws {
        let store = setup()
        let old = ticket(store)!
        WorkBuddyOAuthCredentialGate.shared.invalidate(instanceId: "a")
        store.observeNativeBalance(old, remaining: 900)
        try expect(store.pools.isEmpty, "old native request identity accepted after response")
    }
    @MainActor static func oldTicketAfterGenericRotation() async throws {
        let store = setup()
        let old = ticket(store)!
        ProviderCredentialCache.shared.markCredentialChanged("a")
        store.observeNativeBalance(old, remaining: 900)
        try expect(store.pools.isEmpty, "old generic request epoch accepted")
    }
    @MainActor static func supersededReplyCannotEraseNew() async throws {
        let store = setup()
        let old = ticket(store)!
        let current = ticket(store)!
        store.observeNativeBalance(current, remaining: 8)
        store.observeNativeBalance(old, remaining: nil)
        store.observeNativeBalance(old, remaining: 999)
        try expect(store.pools.values.first?.amounts?.remaining == 8 && !empty(store),
                   "superseded failure/success modified newer observation")
    }
    @MainActor static func refreshStartAndInvalidResultClear() async throws {
        let store = installed()
        let next = ticket(store)!
        try expect(empty(store), "refresh start kept previous success visible")
        store.observeNativeBalance(next, remaining: 8)
        try expect(!empty(store), "refresh result not accepted")
        store.observeNativeBalance(next, remaining: nil)
        try expect(empty(store), "failed/unknown result retained success")
    }
    @MainActor static func wrongNativeInstanceRejected() async throws {
        let store = setup()
        let wrong = NativeBalanceCredentialFence.workBuddy(WorkBuddyOAuthCredentialGate.shared.stamp(instanceId: "b"))
        try expect(store.beginNativeBalanceObservation(instanceId: "a", fence: wrong) == nil,
                   "other instance native stamp accepted")
    }
    @MainActor static func ineligibleDefaultAndCustomEndpoints() async throws {
        for kind in [ProviderInstance.ProviderType.workBuddyChina, .workBuddyAI, .trae] {
            let store = setup(kind)
            ProviderConfigStore.shared.instances[0].customBaseURL = "https://relay.invalid"
            let stamp = WorkBuddyOAuthCredentialGate.shared.stamp(instanceId: "a")
            let result = store.beginNativeBalanceObservation(instanceId: "a", fence: .workBuddy(stamp))
            try expect(result == nil, "custom endpoint accepted native official balance")
        }
        let store = setup(.traeInternational)
        try expect(ticket(store) == nil, "international TRAE accepted WB native fence")
    }
    @MainActor static func sixHourFreshnessAndExpiry() async throws {
        for value in [12.0, -1.0] {
            let store = installed(.trae, amount: value)
            let observed = store.pools.values.first!.observedAt
            let boundary = observed.addingTimeInterval(6 * 3600)
            let lastValid = store.modelView(instanceId: "a", modelId: "m", now: boundary)
            try expect(lastValid.bound.count == 1 && lastValid.effective == .available
                && QuotaPickerHintRules.memberPill(lastValid, pools: store.pools) != nil,
                       "inclusive six-hour boundary dropped early")
            let expiredAt = boundary.addingTimeInterval(0.02)
            let expired = store.modelView(instanceId: "a", modelId: "m", now: expiredAt)
            try expect(expired.bound.count == 1 && expired.effective == .unknown
                && expired.bound.allSatisfy { $0.status.status == .unknown && $0.status.freshness == .expired }
                && QuotaPickerHintRules.memberPill(expired, pools: store.pools) == nil
                && QuotaComposerHintRules.segment(expired, pools: store.pools, now: expiredAt) == nil,
                       "six-hour expired native balance remained presentable")
            let expiry = store.nextModelViewExpiry(instanceId: "a", modelId: "m", now: observed)
            try expect(expiry.map { abs($0.timeIntervalSince(boundary) - 0.01) < 0.0001 } == true,
                       "native expiry not scheduled at inclusive TTL + epsilon")
            try expect(store.nextModelViewExpiry(instanceId: "a", modelId: "m", now: boundary.addingTimeInterval(1)) == nil,
                       "expired pool kept rescheduling")
        }
    }
    @MainActor static func readsDoNotRenewObservation() async throws {
        let store = installed()
        let before = store.pools
        let revisions = store.revisions
        for _ in 0..<100 { _ = store.modelView(instanceId: "a", modelId: "m"); _ = store.nextModelViewExpiry(instanceId: "a", modelId: "m") }
        try expect(store.pools == before && store.revisions == revisions, "hot reads renewed/mutated native snapshot")
    }
    @MainActor static func genericVendorFenceUnchanged() async throws {
        let store = setup(.openAI)
        let descriptor = QuotaStore.descriptor(for: ProviderConfigStore.shared.instances[0])
        let subject = QuotaSubjectID(vendor: .codexSubscription, accountKey: "instance:a")
        store.instanceSubjects["a"] = subject
        store.validatedDescriptors["a"] = descriptor
        store.validatedStamps["a"] = ProviderCredentialCache.shared.cheapCredentialStamp(for: "a")
        var snapshot = NativeRemainingQuotaSnapshot.make(vendor: .workBuddy, instanceId: "a", remaining: 10, now: Date())!
        snapshot.pools[0].subjectId = subject
        store.pools[snapshot.pools[0].id] = snapshot.pools[0]
        store.bindings = snapshot.bindings
        try expect(!empty(store), "generic vendor was forced through native fence")
        ProviderCredentialCache.shared.markCredentialChanged("a")
        try expect(empty(store), "generic epoch validation bypassed")
    }
    @MainActor static func passiveAdapterCannotFetch() async throws {
        _ = setup()
        let descriptor = QuotaStore.descriptor(for: ProviderConfigStore.shared.instances[0])
        for vendor in [QuotaVendor.workBuddy, .trae] {
            let adapter = NativeBalanceQuotaAdapter(vendor: vendor)
            try expect(!adapter.capability(for: descriptor).active && !adapter.capability(for: descriptor).manualRefresh,
                       "native adapter became active")
            do { _ = try await adapter.fetch(QuotaFetchContext()); throw RegressionFailure(description: "native fetch succeeded") }
            catch is QuotaFetchError { }
        }
    }

    @MainActor static func wbCannotCreateUnlimited() async throws {
        try expect(NativeRemainingQuotaSnapshot.make(vendor: .workBuddy, instanceId: "a",
            remaining: -1, now: now) == nil, "WB has no unlimited sentinel")
    }
    @MainActor static func fallbackPackBoundaryAndDirectIndependence() async throws {
        var active = pack(endpoint: 0)
        var base = active["entitlement_base_info"] as! [String: Any]
        base["end_time"] = now.addingTimeInterval(100).timeIntervalSince1970
        active["entitlement_base_info"] = base
        active["expire_time"] = now.addingTimeInterval(60).timeIntervalSince1970
        var future = pack(endpoint: 1)
        var futureBase = future["entitlement_base_info"] as! [String: Any]
        futureBase["start_time"] = now.addingTimeInterval(30).timeIntervalSince1970
        future["entitlement_base_info"] = futureBase
        let packs = [active, future]
        let summary = try parse(["user_entitlement_pack_list": packs])
        try expect(summary.traeRemainingBalance == .finite(75), "future pack included before activation")
        try expect(summary.balanceValidBefore == now.addingTimeInterval(30), "earliest future activation lost")
        let activeOnly = try parse(["user_entitlement_pack_list": [active]])
        try expect(activeOnly.balanceValidBefore == now.addingTimeInterval(60), "expire ignored in favor of later end")
        let direct = try parse(["user_entitlement_pack_list": packs,
            "balance_summary": [["source": 1, "total_balance": 9]]])
        try expect(direct.balanceValidBefore == nil && direct.traeRemainingBalance == .finite(9),
                   "direct official balance incorrectly bound to pack deadline")
    }
    @MainActor static func explicitBoundarySchedulesAndHides() async throws {
        let store = setup(.trae)
        let boundary = Date().addingTimeInterval(120)
        store.observeNativeBalance(ticket(store)!, remaining: 14, validBefore: boundary)
        let observed = store.pools.values.first!.observedAt
        try expect(store.nextModelViewExpiry(instanceId: "a", modelId: "m", now: observed) == boundary,
                   "explicit native boundary not scheduled before TTL")
        let lastValid = store.modelView(instanceId: "a", modelId: "m", now: boundary.addingTimeInterval(-0.01))
        try expect(lastValid.bound.count == 1 && lastValid.effective == .available
            && QuotaPickerHintRules.memberPill(lastValid, pools: store.pools) != nil,
                   "explicit boundary dropped early")
        let expired = store.modelView(instanceId: "a", modelId: "m", now: boundary)
        try expect(expired.bound.count == 1 && expired.effective == .unknown
            && expired.bound.allSatisfy { $0.status.status == .unknown && $0.status.freshness == .expired }
            && QuotaPickerHintRules.memberPill(expired, pools: store.pools) == nil
            && QuotaComposerHintRules.segment(expired, pools: store.pools, now: boundary) == nil,
                   "exclusive native boundary did not hide presentable balance")
        try expect(NativeRemainingQuotaSnapshot.make(vendor: .trae, instanceId: "a", remaining: 5,
            now: now, validBefore: now) == nil, "already expired balance accepted")
    }
    @MainActor static func nativeReadSurfacesFailClosed() async throws {
        let store = installed()
        let sid = store.subjectId(for: "a")!
        try expect(store.subject(sid) != nil && !store.pools(of: sid).isEmpty, "live read surfaces missing")
        WorkBuddyOAuthCredentialGate.shared.invalidate(instanceId: "a")
        try expect(store.subjectId(for: "a") == nil && store.subject(sid) == nil
            && store.pools(of: sid).isEmpty && store.bindings(of: sid).isEmpty
            && store.sharingInstanceIds(for: "a").isEmpty, "side entry leaked revoked native subject")
    }
    static func mixedPersistenceFile() -> QuotaStoreFile {
        var file = QuotaStoreFile()
        let native = [QuotaVendor.workBuddy, .trae].map { vendor in
            NativeRemainingQuotaSnapshot.make(vendor: vendor, instanceId: vendor.rawValue,
                remaining: 17, now: now)!
        }
        for snapshot in native {
            file.pools += snapshot.pools
            file.bindings += snapshot.bindings
            file.subjects.append(QuotaSubject(id: snapshot.subjectId, kind: .credential,
                parent: nil, instanceIds: [snapshot.subjectId.vendor.rawValue], accountLabel: nil,
                plan: nil, state: .available, lastRefresh: nil))
            file.instanceSubjects[snapshot.subjectId.vendor.rawValue] = snapshot.subjectId
            file.summaries.append(QuotaSnapshotSummary(subjectId: snapshot.subjectId,
                source: .providerDashboardAPI, adapterId: "native", capturedAt: now,
                poolKeys: snapshot.pools.map(\.id)))
            file.mappings.append(QuotaManualMapping(id: UUID(), instanceId: "native", modelId: "m",
                poolKey: snapshot.pools[0].id, note: nil, createdAt: now, updatedAt: now))
        }
        // Orphan prefix rows test filtering without an extant native subject.
        file.bindings.append(QuotaPoolBinding(poolKey: QuotaPoolKey(rawValue: "trae:orphan:credits"),
            target: .subject, evidence: .assumedSubjectWide))
        let generic = QuotaSubjectID(vendor: .deepSeek, accountKey: "generic")
        var pool = native[0].pools[0]
        pool.id = QuotaPoolKey(subject: generic, family: "balance")
        pool.subjectId = generic
        file.pools.append(pool)
        file.bindings.append(QuotaPoolBinding(poolKey: pool.id, target: .subject, evidence: .explicitUpstream))
        file.subjects.append(QuotaSubject(id: generic, kind: .credential, parent: nil,
            instanceIds: ["generic"], accountLabel: nil, plan: nil, state: .available, lastRefresh: nil))
        file.instanceSubjects["generic"] = generic
        file.summaries.append(QuotaSnapshotSummary(subjectId: generic, source: .officialQuery,
            adapterId: "generic", capturedAt: now, poolKeys: [pool.id]))
        file.mappings.append(QuotaManualMapping(id: UUID(), instanceId: "generic", modelId: "m",
            poolKey: pool.id, note: "generic", createdAt: now, updatedAt: now))
        for provider in ["workBuddyChina", "workBuddyAI", "trae", "traeInternational", "openAI"] {
            file.capabilities.append(QuotaCapabilityRecord(key: .init(providerType: provider, baseURL: "default"),
                adapterId: "fixture", status: .supported, source: nil, confidence: nil, probedAt: now, detail: nil))
        }
        return file
    }
    static func assertPersistenceSanitized(_ file: QuotaStoreFile?) throws {
        guard let file else { throw RegressionFailure(description: "valid mixed cache failed decode") }
        try expect(file.subjects.count == 1 && file.subjects[0].id.vendor == .deepSeek,
                   "native subjects persisted/restored or generic removed")
        try expect(file.pools.count == 1 && file.pools[0].subjectId.vendor == .deepSeek, "native pools persisted/restored")
        try expect(file.bindings.count == 1 && file.bindings[0].poolKey == file.pools[0].id,
                   "native/orphan binding persisted/restored")
        try expect(file.mappings.count == 1 && file.mappings[0].instanceId == "generic"
            && file.summaries.count == 1 && file.summaries[0].subjectId.vendor == .deepSeek,
                   "native metadata retained or generic metadata lost")
        try expect(file.instanceSubjects.count == 1 && file.instanceSubjects["generic"]?.vendor == .deepSeek,
                   "native instance mapping persisted/restored")
        // Existing capability rows can describe custom relays on native provider
        // kinds. Passive ingest creates no capabilities and must not delete them.
        try expect(file.capabilities.map(\.key.providerType) == ["workBuddyChina", "workBuddyAI", "trae", "traeInternational", "openAI"],
                   "preexisting custom-relay/generic capability records removed")
    }
    @MainActor static func persistenceEncodeExcludesNative() async throws {
        let original = mixedPersistenceFile()
        let data = try QuotaStoreFile.encode(original)
        // Bypass decode sanitization: otherwise a broken encoder could hide
        // behind a correct decoder and this test would falsely pass.
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        try assertPersistenceSanitized(try decoder.decode(QuotaStoreFile.self, from: data))
        try expect(original.pools.count == 3, "encode modified in-memory native observation")
    }
    @MainActor static func persistenceDecodeRejectsLegacyNative() async throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        // Bypass encode sanitization, modeling a polluted preexisting cache.
        let data = try encoder.encode(mixedPersistenceFile())
        try assertPersistenceSanitized(QuotaStoreFile.decode(data))
    }

    @MainActor static func composerUnlimitedAndZeroFormatting() async throws {
        let store = installed(.trae, amount: -1)
        let view = store.modelView(instanceId: "a", modelId: "m")
        let pill = QuotaPickerHintRules.memberPill(view, pools: store.pools)
        let segment = QuotaComposerHintRules.segment(view, pools: store.pools)
        try expect(pill?.text == "∞" && pill?.isPercent == false && pill?.usedPercent == nil,
                   "unlimited picker invented zero/percent")
        try expect(segment?.highlight == "∞", "unlimited did not reach composer figure")
        let zero = installed(amount: 0)
        let zeroView = zero.modelView(instanceId: "a", modelId: "m")
        let zeroPill = QuotaPickerHintRules.memberPill(zeroView, pools: zero.pools)
        try expect(zeroPill != nil && zeroPill?.isPercent == false && zeroPill?.level == .depleted,
                   "real zero missing/not exhausted in shared display rule")
    }
    @MainActor static func pendingBoundaryLatchesEarlyFinish() async throws {
        let pending = PendingObservation()
        pending.finish()
        await pending.wait()
        try expect(!pending.suspended, "early finish lost its wakeup")
        let entered = await pending.waitUntilSuspended()
        try expect(!entered, "finished boundary advertised a suspended waiter")
        pending.finish() // Idempotent cleanup must not resume twice.
    }
    @MainActor static func suspendedOldObservationRejected() async throws {
        let store = setup(.trae)
        let old = ticket(store)!
        let pending = PendingObservation()
        let task = Task { @MainActor in
            await pending.wait()
            // Request captured before await, NEVER recaptured after response.
            store.observeNativeBalance(old, remaining: 999)
        }
        guard await pending.waitUntilSuspended() else {
            task.cancel()
            store.invalidateNativeBalance(instanceId: "a")
            pending.finish()
            await task.value
            throw RegressionFailure(description: "fake boundary did not suspend before timeout")
        }
        ProviderCredentialCache.shared.markCredentialChanged("a")
        store.observeNativeBalance(ticket(store)!, remaining: 6)
        pending.finish(); await task.value
        try expect(store.pools.values.first?.amounts?.remaining == 6, "old post-await ticket overwrote current response")
    }
    @MainActor static func traeConfigABARevokesTicket() async throws {
        let store = setup(.trae)
        let old = ticket(store)!
        ProviderConfigStore.shared.instances[0].isEnabled = false
        ProviderConfigStore.shared.instances[0].isEnabled = true
        store.observeNativeBalance(old, remaining: 99)
        try expect(store.pools.isEmpty, "TRAE config UUID ABA ticket accepted")
    }
    @MainActor static func unrelatedChangesDoNotRevoke() async throws {
        let store = installed()
        ProviderConfigStore.shared.instances[1].customBaseURL = "https://different.invalid"
        ProviderCredentialCache.shared.markCredentialChanged("b")
        WorkBuddyOAuthCredentialGate.shared.invalidate(instanceId: "b")
        try expect(!empty(store), "unrelated config/auth revoked instance a")
    }


    @MainActor static func wbEngineAcceptedBalanceOnly() async throws {
        let account = WorkBuddyCheckInEngine.Account(id: "a", region: .china, identity: "account",
            enabled: true, authenticated: true)
        var paths: [String] = []
        var events: [Double?] = []
        let engine = WorkBuddyCheckInEngine(account: { _ in account }, now: { now }) { _, path in
            paths.append(path)
            let body: [String: Any] = path.hasSuffix("checkin-activity-status")
                ? ["code": 0, "data": ["today_checked_in": true, "today_credit": 999]]
                : ["code": 0, "data": ["TotalCredits": 13, "today_credit": 999]]
            return .init(status: 200, data: try JSONSerialization.data(withJSONObject: body))
        }
        engine.balanceObserved = { _, remaining in events.append(remaining) }
        var restored = WorkBuddyCheckInEngine.Record(identity: "account")
        restored.balance = 777
        engine.restore(["a": restored])
        try expect(events.isEmpty, "WB restore relabeled durable record as new observation")
        await engine.run("a", intent: .status)
        try expect(events.count == 1 && events[0] == 13, "WB reward/status or old record reached callback")
        try expect(paths == ["/billing/meter/checkin-activity-status", "/billing/meter/get-user-resource-summary"],
                   "WB injected transport unexpectedly called check-in/trial")
    }
    @MainActor static func wbEngineFailedActionRevokesPriorBalance() async throws {
        let account = WorkBuddyCheckInEngine.Account(id: "a", region: .china,
            identity: "account", enabled: true, authenticated: true)
        var balance: Double? = 77
        var starts = 0
        var paths: [String] = []
        let engine = WorkBuddyCheckInEngine(account: { _ in account }, now: { now }) { _, path in
            paths.append(path)
            return .init(status: 500, data: Data())
        }
        engine.balanceRefreshStarted = { _ in starts += 1; balance = nil }
        engine.balanceObserved = { _, value in balance = value }
        await engine.run("a", intent: .status)
        try expect(starts == 1 && balance == nil && engine.record("a")?.error == .server,
                   "WB failed status retained prior balance or revoked outside accepted new flight")
        try expect(paths == ["/billing/meter/checkin-activity-status"],
                   "WB status failure unexpectedly continued to credits/check-in/trial")
    }
    @MainActor static func wbEngineRevokedFlightCannotPublish() async throws {
        let account = WorkBuddyCheckInEngine.Account(id: "a", region: .international,
            identity: "account", enabled: true, authenticated: true)
        let pending = PendingObservation()
        var events = 0
        let engine = WorkBuddyCheckInEngine(account: { _ in account }, now: { now }) { _, _ in
            await pending.wait() // Intentionally ignores task cancellation.
            return .init(status: 200, data: Data("{\"code\":0,\"data\":{\"TotalCredits\":99}}".utf8))
        }
        engine.balanceObserved = { _, _ in events += 1 }
        let task = Task { @MainActor in await engine.run("a", intent: .status) }
        guard await pending.waitUntilSuspended() else {
            task.cancel()
            engine.reset("a")
            pending.finish()
            await task.value
            throw RegressionFailure(description: "WB fake transport did not suspend before timeout")
        }
        engine.reset("a")
        pending.finish(); await task.value
        try expect(events == 0 && engine.record("a") == nil, "WB revoked flight emitted accepted callback")
    }
    @MainActor static func traeEngineAcceptedSummaryOnly() async throws {
        let account = TraeCheckInEngine.Account(id: "a", identity: "account", generation: UUID(), configuration: UUID())
        var events: [TraeCreditSummary.Amount?] = []
        var calls = 0
        let engine = TraeCreditRefreshEngine(account: { _ in account }, now: { now }) { _ in
            calls += 1
            let data = calls == 1
                ? Data("{\"balance_summary\":[{\"source\":1,\"total_balance\":11}],\"total_balance\":999}".utf8)
                : Data("{\"total_balance\":999,\"credits\":123}".utf8)
            return .init(status: 200, data: data)
        }
        engine.balanceObserved = { _, summary in events.append(summary.traeRemainingBalance) }
        await engine.refresh("a")
        try expect(events == [.finite(11)], "TRAE engine callback did not use parsed pure balance")
        await engine.refresh("a")
        try expect(events.count == 2 && events[1] == nil, "TRAE combined/status got relabeled as pure balance")
        engine.reset("a")
        try expect(events.count == 2, "TRAE reset manufactured callback")
    }
    @MainActor static func traeEngineRevokedFlightCannotPublish() async throws {
        let account = TraeCheckInEngine.Account(id: "a", identity: "account", generation: UUID(), configuration: UUID())
        let pending = PendingObservation()
        var events = 0
        let engine = TraeCreditRefreshEngine(account: { _ in account }, now: { now }) { _ in
            await pending.wait() // Intentionally ignores task cancellation.
            return .init(status: 200, data: Data("{\"balance_summary\":[{\"source\":1,\"total_balance\":99}]}".utf8))
        }
        engine.balanceObserved = { _, _ in events += 1 }
        let task = Task { @MainActor in await engine.refresh("a") }
        guard await pending.waitUntilSuspended() else {
            task.cancel()
            engine.reset("a")
            pending.finish()
            await task.value
            throw RegressionFailure(description: "TRAE fake transport did not suspend before timeout")
        }
        engine.reset("a")
        pending.finish(); await task.value
        try expect(events == 0 && engine.record("a") == nil, "TRAE revoked flight emitted accepted callback")
    }

    @MainActor static func main() async {
        await run("WB remaining not daily reward", wbRemainingNotReward)
        await run("WB rejects bool negative nonfinite and absent", wbInvalidInputs)
        await run("WB zero and valid numeric strings", wbZeroAndNumericString)
        await run("TRAE direct source=1 beats endpoint sum and combined", traeDirectPriority)
        await run("TRAE combined/status credits are not balance", traeCombinedAndStatusNotBalance)
        await run("TRAE complete endpoint fallback", traeCompleteFallback)
        await run("TRAE incomplete endpoint fallback stays unknown", traeIncompleteFallback)
        await run("TRAE first direct source only", traeFirstSourceOnly)
        await run("TRAE invalid direct values", traeDirectInvalidInputs)
        await run("TRAE zero and real unlimited", traeZeroAndUnlimited)
        await run("native conversion invalid values and vendor", conversionRejectsInvalid)
        await run("native zero unlimited and account scope", conversionZeroUnlimitedAndScope)
        await run("WB rejects invented unlimited", wbCannotCreateUnlimited)
        await run("TRAE earliest pack start/end/expiry and direct independence", fallbackPackBoundaryAndDirectIndependence)
        await run("native validBefore expiry scheduling", explicitBoundarySchedulesAndHides)
        await run("passive ingest serves all instance models", passiveIngestAndModels)
        await run("zero exhausted / unlimited available", zeroAndUnlimitedStatus)
        await run("native per-instance isolation", instanceIsolation)
        await run("generic epoch revokes native read", genericEpochRevokesNative)
        await run("WB gate revokes read before notifications", wbNativeGateRevokesRead)
        await run("TRAE gate revokes read before notifications", traeNativeGateRevokesRead)
        await run("config ABA delete disable type credential endpoint", configABATransitions)
        await run("old native ticket rejected", oldTicketAfterNativeRotation)
        await run("old generic ticket rejected", oldTicketAfterGenericRotation)
        await run("superseded success/failure cannot erase newer value", supersededReplyCannotEraseNew)
        await run("refresh start and unknown result clear", refreshStartAndInvalidResultClear)
        await run("cross-instance native stamp rejected", wrongNativeInstanceRejected)
        await run("native default OAuth endpoint eligibility", ineligibleDefaultAndCustomEndpoints)
        await run("finite and unlimited six-hour freshness and expiry", sixHourFreshnessAndExpiry)
        await run("repeated reads do not renew success", readsDoNotRenewObservation)
        await run("generic vendors preserve generic fence", genericVendorFenceUnchanged)
        await run("native passive adapter cannot fetch", passiveAdapterCannotFetch)
        await run("all native subject read surfaces fail closed", nativeReadSurfacesFailClosed)
        await run("encode excludes native but preserves generic", persistenceEncodeExcludesNative)
        await run("decode discards preexisting native cache", persistenceDecodeRejectsLegacyNative)
        await run("native composer unlimited and zero formatting", composerUnlimitedAndZeroFormatting)
        await run("fake transport early finish remains latched", pendingBoundaryLatchesEarlyFinish)
        await run("post-await old captured identity rejected", suspendedOldObservationRejected)
        await run("TRAE native config generation rejects ABA", traeConfigABARevokesTicket)
        await run("unrelated instance config/auth unaffected", unrelatedChangesDoNotRevoke)
        await run("real WB engine accepted summary not reward/restore", wbEngineAcceptedBalanceOnly)
        await run("real WB failed status revokes prior balance on accepted start", wbEngineFailedActionRevokesPriorBalance)
        await run("real WB engine revokes post-await callback", wbEngineRevokedFlightCannotPublish)
        await run("real TRAE engine accepted pure summary", traeEngineAcceptedSummaryOnly)
        await run("real TRAE engine revokes post-await callback", traeEngineRevokedFlightCannotPublish)
        print("SUMMARY runtime: \(passed) PASS, \(failed) FAIL")
        if failed > 0 { exit(1) }
    }
}
