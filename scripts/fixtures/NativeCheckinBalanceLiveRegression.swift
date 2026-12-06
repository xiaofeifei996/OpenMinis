// Foundation-only offline fixture. Engine/model/store methods are injected
// unchanged. Transport returns local JSON and deliberately ignores cancellation
// at suspended boundaries; no URLSession, credentials, app UI or disk is used.
/*@@NATIVE_SUPPORT@@*/

struct LiveFailure: Error, CustomStringConvertible { let description: String }

@MainActor final class WBFixture {
    let store: QuotaStore
    var account: WorkBuddyCheckInEngine.Account?
    var summary: Any = 100
    var checked = false
    var failStatus = false
    var failSummary = false
    var invalidSummary = false
    var paths: [String] = []
    var observed: [Double?] = []
    var starts = 0
    var pending: PendingObservation?
    var pendingStatus: PendingObservation?
    private var observation: NativeBalanceObservation?
    lazy var engine: WorkBuddyCheckInEngine = {
        let value = WorkBuddyCheckInEngine(account: { [weak self] _ in self?.account }, now: { NativeCheckinBalanceLiveRegression.now }) {
            [unowned self] _, path in
            self.paths.append(path)
            if path.hasSuffix("checkin-activity-status") {
                if self.failStatus { throw WorkBuddyCheckInEngine.Failure.network }
                let checked = self.checked
                await self.pendingStatus?.wait()
                return try NativeCheckinBalanceLiveRegression.wbReply(["code": 0, "data": [
                    "today_checked_in": checked, "today_credit": 999]])
            }
            if path.hasSuffix("daily-checkin") {
                self.checked = true
                return try NativeCheckinBalanceLiveRegression.wbReply(["code": 0])
            }
            if path.hasSuffix("get-user-resource-summary") {
                // Capture payload before suspension, as a real server reply can
                // belong to an older flight. Do NOT check cancellation here.
                let body: [String: Any] = self.invalidSummary ? [:] : ["TotalCredits": self.summary]
                let ticket = NativeCheckinBalanceLiveRegression.ticket(self.store)
                self.observation = ticket
                let gate = self.pending
                await gate?.wait()
                if self.failSummary { throw WorkBuddyCheckInEngine.Failure.network }
                return try NativeCheckinBalanceLiveRegression.wbReply(["code": 0, "data": body])
            }
            throw LiveFailure(description: "unexpected WB route: \(path)")
        }
        // Explicit IO seam: production acceptance/flight validation happens
        // INSIDE the injected engine. Store lifecycle/Combine remain static-only.
        value.balanceRefreshStarted = { [unowned self] _ in
            self.starts += 1
            self.observation = nil
            self.store.invalidateNativeBalance(instanceId: "a")
        }
        value.balanceObserved = { [unowned self] _, amount in
            self.observed.append(amount)
            if let ticket = self.observation { self.store.observeNativeBalance(ticket, remaining: amount) }
        }
        return value
    }()
    init() {
        store = NativeCheckinBalanceLiveRegression.setup()
        account = .init(id: "a", region: .china, identity: "fixture-A", enabled: true, authenticated: true,
                        credentialVersion: WorkBuddyOAuthCredentialGate.shared.stamp(instanceId: "a").generation,
                        configurationVersion: NativeBalanceConfigurationGate.generation("a"))
    }
}

@MainActor final class TraeFixture {
    let store: QuotaStore
    var account: TraeCheckInEngine.Account?
    var summary: Any = 100
    var checked = false
    var invalid = false
    var offline = false
    var events: [String] = []
    var observed: [TraeCreditSummary.Amount?] = []
    var pending: PendingObservation?
    private var observation: NativeBalanceObservation?
    lazy var checkin = TraeCheckInEngine(account: { [weak self] _ in self?.account }, now: { NativeCheckinBalanceLiveRegression.now }) {
        [unowned self] _, endpoint in
        self.events.append(endpoint.rawValue)
        switch endpoint {
        case .status: return try NativeCheckinBalanceLiveRegression.traeReply([
            "code": 0, "data": ["checked_in": self.checked, "credits": 999]])
        case .claim:
            self.checked = true
            return try NativeCheckinBalanceLiveRegression.traeReply(["code": 0])
        }
    }
    lazy var credits: TraeCreditRefreshEngine = {
        let value = TraeCreditRefreshEngine(account: { [weak self] _ in self?.account }, now: { NativeCheckinBalanceLiveRegression.now }) {
            [unowned self] _ in
            self.events.append("entitlements")
            let body: [String: Any] = self.invalid ? ["credits": 999] : [
                "balance_summary": [["source": 1, "total_balance": self.summary]], "total_balance": 9999]
            self.observation = NativeCheckinBalanceLiveRegression.ticket(self.store)
            let gate = self.pending
            await gate?.wait()
            if self.offline { throw URLError(.notConnectedToInternet) }
            return try NativeCheckinBalanceLiveRegression.traeReply(body)
        }
        value.balanceObserved = { [unowned self] _, summary in
            let amount = summary.traeRemainingBalance
            self.observed.append(amount)
            let number: Double?
            switch amount { case .finite(let value): number = value; case .unlimited: number = -1; case nil: number = nil }
            if let ticket = self.observation {
                self.store.observeNativeBalance(ticket, remaining: number, validBefore: summary.balanceValidBefore)
            }
        }
        return value
    }()
    init() {
        store = NativeCheckinBalanceLiveRegression.setup(.trae)
        let config = ProviderConfigStore.shared.instance(for: "a")!.traeCheckInConfiguration
        account = .init(id: "a", identity: "fixture-A", generation: TraeCheckInCredentialGate.shared.stamp("a").generation,
                        configuration: TraeCheckInConfigurationGate.shared.generation(for: config)!)
    }
    // Fixture orchestration ONLY. Actual Store order/invalidation is separately
    // checked against the real run method; no claim to executing its lifecycle.
    func run() async {
        let original = account
        store.invalidateNativeBalance(instanceId: "a")
        credits.reset("a")
        await checkin.run("a", intent: .manual)
        guard !Task.isCancelled, account == original else { return }
        store.invalidateNativeBalance(instanceId: "a")
        await credits.refresh("a")
    }
}

@main struct NativeCheckinBalanceLiveRegression {
    @MainActor static var passed = 0
    @MainActor static var failed = 0
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw LiveFailure(description: message) }
    }
    @MainActor static func run(_ name: String, _ body: () async throws -> Void) async {
        do { try await body(); passed += 1; print("PASS runtime: \(name)") }
        catch { failed += 1; print("FAIL runtime: \(name): \(error)") }
    }
    static func wbReply(_ body: [String: Any]) throws -> WorkBuddyCheckInEngine.Reply {
        .init(status: 200, data: try JSONSerialization.data(withJSONObject: body))
    }
    static func traeReply(_ body: [String: Any]) throws -> TraeCheckInProtocol.Reply {
        .init(status: 200, data: try JSONSerialization.data(withJSONObject: body))
    }
    /*@@HELPERS@@*/
    @MainActor static func amount(_ store: QuotaStore) -> Decimal? {
        let view = store.modelView(instanceId: "a", modelId: "model")
        guard QuotaComposerHintRules.segment(view, pools: store.pools) != nil,
              let key = view.bound.first?.poolKey else { return nil }
        return store.pools[key]?.amounts?.remaining
    }
    @MainActor static func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { await Task.yield() }
        return condition()
    }
    @MainActor static func wbFreshRepeatedAndConsumed() async throws {
        let r = WBFixture()
        await r.engine.run("a", intent: .status)
        try require(amount(r.store) == 100, "fresh status must publish summary 100")
        r.summary = 150
        await r.engine.run("a", intent: .manual)
        try require(amount(r.store) == 150, "manual check-in must publish new 150, not old100/reward999")
        r.summary = 120
        await r.engine.run("a", intent: .manual)
        try require(amount(r.store) == 120, "already-signed refresh must reflect consumed120, not cached150")
        try require(r.observed == [100, 150, 120] && r.starts == 3, "each accepted flight observes exactly once")
        try require(r.paths.filter { $0.hasSuffix("daily-checkin") }.count == 1, "repeated signed check-in sent duplicate POST")
        try require(r.engine.record("a")?.balance == 120, "details engine record did not advance")
    }
    @MainActor static func wbCheckedAutomaticReadsSummary() async throws {
        let r = WBFixture(); r.checked = true
        r.engine.setAutomatic(true, id: "a")
        await r.engine.run("a", intent: .automatic)
        try require(r.engine.checkedToday("a") && amount(r.store) == 100, "first status did not confirm checked day")
        r.paths = []; r.summary = 150
        await r.engine.run("a", intent: .automatic)
        try require(r.paths.map { $0.components(separatedBy: "/").last! } ==
                    ["checkin-activity-status", "get-user-resource-summary"],
                    "cached checked day skipped automatic summary read or sent claim")
        try require(r.observed == [100, 150] && amount(r.store) == 150,
                    "automatic foreground read retained cached100")
    }
    @MainActor static func wbCheckedAutomaticFalseStatusNeverClaims() async throws {
        let r = WBFixture(); r.checked = true
        await r.engine.run("a", intent: .status)
        r.engine.setAutomatic(true, id: "a")
        r.checked = false; r.paths = []; r.summary = 120
        await r.engine.run("a", intent: .automatic)
        try require(r.paths.filter { $0.hasSuffix("checkin-activity-status") }.count == 1
                    && r.paths.filter { $0.hasSuffix("get-user-resource-summary") }.count == 1,
                    "checked-at-entry auto must still query status and summary")
        try require(!r.paths.contains { $0.hasSuffix("daily-checkin") },
                    "later false status escalated a read-only automatic flight into a claim")
        try require(amount(r.store) == 120 && r.observed == [100, 120], "read-only auto did not publish consumed120")
    }
    @MainActor static func wbConfigurationEpochChangedLate() async throws {
        for suspendStatus in [false, true] {
            let r = WBFixture()
            let gate = PendingObservation()
            if suspendStatus { r.pendingStatus = gate } else { r.pending = gate }
            let old = Task { @MainActor in await r.engine.run("a", intent: .status) }
            let entered = await gate.waitUntilSuspended()
            // Full config A→deleted→A, same native identity/credentials. Engine
            // must reject before a late status could acquire a fresh ticket.
            let original = ProviderConfigStore.shared.instances
            let before = r.account?.configurationVersion
            ProviderConfigStore.shared.instances = []
            ProviderConfigStore.shared.instances = original
            r.account?.configurationVersion = NativeBalanceConfigurationGate.generation("a")
            let changed = before != r.account?.configurationVersion
            gate.finish(); await old.value
            try require(entered && changed && r.observed.isEmpty && amount(r.store) == nil,
                        "old config epoch late response published after ABA")
            if suspendStatus {
                try require(!r.paths.contains { $0.hasSuffix("get-user-resource-summary") },
                            "old pre-summary flight captured fresh config ticket")
            }
            r.pendingStatus = nil; r.pending = nil; r.summary = 120
            await r.engine.run("a", intent: .status)
            try require(r.observed == [120] && amount(r.store) == 120, "new config could not retry")
        }
    }
    @MainActor static func wbNetworkFailureThenRetry() async throws {
        let r = WBFixture()
        await r.engine.run("a", intent: .status)
        r.failStatus = true
        await r.engine.run("a", intent: .manual)
        try require(amount(r.store) == nil && r.observed == [100], "failed status retained old composer balance or fabricated result")
        try require(r.engine.record("a")?.balance == nil && r.engine.record("a")?.credits == nil,
                    "failed refresh retained old native detail balance/summary")
        try require(r.engine.record("a")?.error == .network, "network failure lost category")
        r.failStatus = false; r.summary = 150
        await r.engine.run("a", intent: .manual)
        try require(amount(r.store) == 150 && r.engine.record("a")?.error == nil, "manual retry could not replace failure")
    }
    @MainActor static func wbInvalidSummaryThenRetry() async throws {
        let r = WBFixture()
        await r.engine.run("a", intent: .status)
        let invalidValues: [Any] = [true, -1, "nan", NSNull()]
        for invalid in invalidValues {
            r.summary = invalid
            await r.engine.run("a", intent: .status)
            try require(amount(r.store) == nil && r.engine.record("a")?.balance == nil,
                        "invalid summary must stay unknown, never previous100 or zero")
        }
        r.invalidSummary = true
        await r.engine.run("a", intent: .status)
        try require(amount(r.store) == nil, "missing TotalCredits retained stale balance")
        r.invalidSummary = false; r.summary = 120
        await r.engine.run("a", intent: .status)
        try require(amount(r.store) == 120, "valid summary after invalid input not retriable")
    }
    @MainActor static func wbPendingClearsOldRecord() async throws {
        let r = WBFixture()
        await r.engine.run("a", intent: .status)
        let gate = PendingObservation(); r.pending = gate; r.summary = 150
        let task = Task { @MainActor in await r.engine.run("a", intent: .status) }
        let entered = await gate.waitUntilSuspended()
        let composerCleared = amount(r.store) == nil
        let recordCleared = r.engine.record("a")?.balance == nil && r.engine.record("a")?.credits == nil
        gate.finish(); await task.value
        try require(entered && composerCleared && recordCleared, "new in-flight refresh still presents previous100")
        try require(amount(r.store) == 150, "accepted pending result was not published")
    }
    @MainActor static func wbCoalescedWaiterCancel() async throws {
        let r = WBFixture()
        let gate = PendingObservation(); r.pending = gate
        let first = Task { @MainActor in await r.engine.run("a", intent: .status) }
        let entered = await gate.waitUntilSuspended()
        let second = Task { @MainActor in await r.engine.run("a", intent: .status) }
        let joined = await waitUntil { r.engine.liveRegressionWaiterCount == 2 }
        first.cancel()
        let detached = await waitUntil { r.engine.liveRegressionWaiterCount == 1 }
        gate.finish(); await first.value; await second.value
        try require(entered && joined && detached, "coalesced waiter handshake failed")
        try require(r.starts == 1 && r.observed == [100] && amount(r.store) == 100,
                    "one cancelled waiter cancelled surviving waiter, duplicated IO, or cleared accepted result")
    }
    @MainActor static func wbAllWaitersCancelLateReply() async throws {
        let r = WBFixture()
        let gate = PendingObservation(); r.pending = gate
        let task = Task { @MainActor in await r.engine.run("a", intent: .status) }
        let entered = await gate.waitUntilSuspended()
        task.cancel()
        let cancelled = await waitUntil { !r.engine.busy("a") }
        gate.finish(); await task.value
        try require(entered && cancelled && r.observed.isEmpty && amount(r.store) == nil,
                    "cancelled WB transport's late success published")
        r.pending = nil; r.summary = 120
        await r.engine.run("a", intent: .status)
        try require(amount(r.store) == 120, "cancelled flight prevented retry")
    }
    @MainActor static func wbIdentityChangedLateCannotOverwrite() async throws {
        let r = WBFixture()
        let gate = PendingObservation(); r.pending = gate; r.summary = 100
        let old = Task { @MainActor in await r.engine.run("a", intent: .status) }
        let entered = await gate.waitUntilSuspended()
        r.engine.reset("a")
        r.account = .init(id: "a", region: .china, identity: "fixture-B", enabled: true, authenticated: true,
                          credentialVersion: WorkBuddyOAuthCredentialGate.shared.stamp(instanceId: "a").generation,
                        configurationVersion: NativeBalanceConfigurationGate.generation("a"))
        r.pending = nil; r.summary = 150
        await r.engine.run("a", intent: .status)
        gate.finish(); await old.value
        try require(entered && r.observed == [150] && amount(r.store) == 150,
                    "old account late completion overwrote/erased newer WB result")
    }
    @MainActor static func traeFreshRepeatedAndConsumed() async throws {
        let r = TraeFixture()
        await r.run()
        try require(r.events == ["status", "claim", "status", "entitlements"], "TRAE entitlement queried before claim confirmation")
        try require(amount(r.store) == 100 && r.observed == [.finite(100)], "status credits999 used as balance")
        r.events = []; r.summary = 150
        await r.run()
        try require(r.events == ["status", "entitlements"] && amount(r.store) == 150, "repeated TRAE run omitted entitlement refresh")
        r.summary = 120
        await r.run()
        try require(r.observed == [.finite(100), .finite(150), .finite(120)] && amount(r.store) == 120,
                    "TRAE summary did not follow 100→150→consumed120")
    }
    @MainActor static func traeNetworkInvalidRetry() async throws {
        let r = TraeFixture()
        await r.run()
        r.offline = true
        await r.run()
        try require(amount(r.store) == nil && r.credits.record("a")?.summary == nil,
                    "TRAE network failure retained old100")
        try require(r.credits.record("a")?.error == .offline, "TRAE network error classification changed")
        r.offline = false; r.invalid = true
        await r.run()
        try require(amount(r.store) == nil && r.credits.record("a")?.error == .invalidResponse,
                    "TRAE invalid/status-only response leaked previous balance")
        r.invalid = false; r.summary = 120
        await r.run()
        try require(amount(r.store) == 120 && r.observed == [.finite(100), .finite(120)], "TRAE retry failed")
    }
    @MainActor static func traeCancelledLateThenNewSuccess() async throws {
        let r = TraeFixture()
        let gate = PendingObservation(); r.pending = gate
        let old = Task { @MainActor in await r.credits.refresh("a") }
        let entered = await gate.waitUntilSuspended()
        r.credits.reset("a")
        r.pending = nil; r.summary = 150
        await r.credits.refresh("a")
        gate.finish(); await old.value
        try require(entered && amount(r.store) == 150 && r.observed == [.finite(150)],
                    "cancelled entitlement response erased/replaced newer accepted result")
    }
    @MainActor static func traeIdentityAndConfigurationChangedLate() async throws {
        for configChanged in [false, true] {
            let r = TraeFixture()
            let gate = PendingObservation(); r.pending = gate
            let old = Task { @MainActor in await r.credits.refresh("a") }
            let entered = await gate.waitUntilSuspended()
            let account = r.account!
            r.account = .init(id: "a", identity: configChanged ? account.identity : "fixture-B",
                              generation: configChanged ? account.generation : UUID(),
                              configuration: configChanged ? UUID() : account.configuration)
            r.pending = nil; r.summary = 120
            await r.credits.refresh("a")
            gate.finish(); await old.value
            try require(entered && r.observed == [.finite(120)] && amount(r.store) == 120,
                        "late old identity/configuration result overwrote new120")
        }
    }
    @MainActor static func traeCoalescedDoesNotCancelOwner() async throws {
        let r = TraeFixture()
        let gate = PendingObservation(); r.pending = gate
        let owner = Task { @MainActor in await r.credits.refresh("a") }
        let entered = await gate.waitUntilSuspended()
        // Joining may be await-or-return according to engine API; never allow
        // duplicate transport or cancellation of the original accepted flight.
        var joined = false
        let duplicate = Task { @MainActor in
            joined = true
            await r.credits.refresh("a")
        }
        let started = await waitUntil { joined }
        duplicate.cancel()
        gate.finish(); await owner.value; await duplicate.value
        try require(entered && started && r.events == ["entitlements"] && r.observed == [.finite(100)],
                    "coalesced TRAE call duplicated transport or revoked owner's result")
        try require(amount(r.store) == 100, "late duplicate waiter erased accepted100")
    }
    @MainActor static func expiredBalanceNotReanimated() async throws {
        let store = setup(.trae)
        let boundary = Date().addingTimeInterval(10)
        store.observeNativeBalance(ticket(store)!, remaining: 100, validBefore: boundary)
        let view = store.modelView(instanceId: "a", modelId: "m", now: boundary)
        try require(view.bound.count == 1 && view.effective == .unknown
                    && view.bound.allSatisfy { $0.status.freshness == .expired }, "expired binding diagnostic/status mismatch")
        try require(QuotaComposerHintRules.segment(view, pools: store.pools, now: boundary) == nil
                    && QuotaPickerHintRules.memberPill(view, pools: store.pools) == nil,
                    "expired100 still exposed to picker/composer")
        let next = ticket(store)!
        store.observeNativeBalance(next, remaining: 150)
        try require(amount(store) == 150, "fresh observation could not replace expired100")
        let replacement = ticket(store)!
        store.observeNativeBalance(replacement, remaining: 120)
        store.observeNativeBalance(next, remaining: 999)
        store.observeNativeBalance(next, remaining: nil)
        try require(amount(store) == 120, "superseded success/failure reanimated old balance")
    }
    @MainActor static func main() async {
        await run("WB fresh repeated manual and consumed balance 100→150→120", wbFreshRepeatedAndConsumed)
        await run("WB checked automatic still reads authoritative summary", wbCheckedAutomaticReadsSummary)
        await run("WB checked automatic false status must never claim", wbCheckedAutomaticFalseStatusNeverClaims)
        await run("WB config epoch changed late cannot publish or acquire fresh ticket", wbConfigurationEpochChangedLate)
        await run("WB failure clears record and composer then manual retry", wbNetworkFailureThenRetry)
        await run("WB invalid summary clears then valid retry", wbInvalidSummaryThenRetry)
        await run("WB pending refresh clears previous record", wbPendingClearsOldRecord)
        await run("WB coalesced waiter cancellation preserves survivor", wbCoalescedWaiterCancel)
        await run("WB all waiters cancelled ignores late transport", wbAllWaitersCancelLateReply)
        await run("WB changed identity late completion cannot overwrite", wbIdentityChangedLateCannotOverwrite)
        await run("TRAE status claim status then entitlement and repeated consumption", traeFreshRepeatedAndConsumed)
        await run("TRAE offline invalid summary retry", traeNetworkInvalidRetry)
        await run("TRAE reset late completion cannot erase newer success", traeCancelledLateThenNewSuccess)
        await run("TRAE identity and configuration late response", traeIdentityAndConfigurationChangedLate)
        await run("TRAE duplicate cancellation preserves owner", traeCoalescedDoesNotCancelOwner)
        await run("expired native balance hidden then refreshed without late replay", expiredBalanceNotReanimated)
        print("SUMMARY runtime: \(passed) PASS, \(failed) FAIL")
        if failed != 0 { exit(1) }
    }
}

// Read-only test probes into the injected declaration in the same file. No
// transition, fake waiter or substitute acceptance policy is implemented here.
extension WorkBuddyCheckInEngine {
    fileprivate var liveRegressionWaiterCount: Int { flights["a"]?.waiters.count ?? 0 }
}
