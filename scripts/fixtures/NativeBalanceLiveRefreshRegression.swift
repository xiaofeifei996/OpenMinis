// Offline Foundation-only template. Named slots receive BYTE-EXACT production
// declarations, never a rewritten scheduler. Boundary IO/config/identity are
// explicit fakes. This does not execute UIKit, QuotaStore lifecycle or HTTP.
import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Linux)
import Glibc
#else
import Darwin
#endif

// Config and identity boundaries only. Epoch sources are deterministic in-memory
// fakes; the production Context.make and Consumption.sameIdentity are extracted.
enum WorkBuddyRegion: Sendable, Equatable { case china, international }
struct ProviderInstance: Sendable, Equatable {
    enum Kind: Sendable { case workBuddyChina, workBuddyAI, trae, traeInternational, openAI }
    enum Credential: Sendable { case oauth, apiKey }
    var id: String
    var providerType: Kind = .workBuddyChina
    var isEnabled = true
    var credentialType: Credential = .oauth
    var effectiveCustomBaseURL: String? = nil
    var traeCheckInConfiguration: String { id }
}
struct QuotaInstanceDescriptor: Sendable, Equatable {
    let instanceId: String
    let instance: ProviderInstance
}
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var instances: [ProviderInstance] = []
    func instance(for id: String) -> ProviderInstance? { instances.first { $0.id == id } }
}
@MainActor enum NativeBalanceConfigurationGate {
    static var epochs: [String: UUID] = [:]
    static func generation(_ id: String) -> UUID {
        if epochs[id] == nil { epochs[id] = UUID() }
        return epochs[id]!
    }
}
@MainActor final class TraeCheckInConfigurationGate {
    static let shared = TraeCheckInConfigurationGate()
    func generation(for id: String) -> UUID? { NativeBalanceConfigurationGate.generation(id) }
}
@MainActor enum QuotaStore {
    static func descriptor(for instance: ProviderInstance) -> QuotaInstanceDescriptor {
        .init(instanceId: instance.id, instance: instance)
    }
}
struct FixtureStamp: Equatable { let instanceId: String; let generation: UInt64 }
enum NativeBalanceCredentialFence {
    case workBuddy(FixtureStamp)
    case trae(FixtureStamp, configuration: UUID)
}
struct NativeBalanceObservation { let id = UUID(); let instanceId: String }
enum QuotaRefreshDecision: Equatable {
    case allowed, tooSoon(until: Date), backoff(until: Date)
}
struct QuotaError: Equatable {
    enum Kind { case unauthorized, badResponse, server, missingCredential, network }
    let kind: Kind
    let detail: String
    let httpStatus: Int?
    let at: Date
    let retryAfter: Date?
}
enum QuotaRefreshResult: Equatable {
    case refreshed, failed(QuotaError), blocked(QuotaRefreshDecision), unsupported, superseded
}
// Explicit OFFLINE FAKE app boundaries, never system Keychain or live cache.
// The manager's byte-exact DEFAULT persist closure calls these adapters. Reads,
// writes, epochs and audit receipts here contain synthetic fixture data only.
final class OfflineOAuthBytes: @unchecked Sendable {
    struct Entry {
        var values: [String: String]
        var epoch: UInt64 = 0
        var writes = 0
        var reads = 0
        var preserved = true
        var sinkRoutes: [String] = []
    }
    static let shared = OfflineOAuthBytes()
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    func seed(_ id: String, values: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        precondition(entries[id] == nil)
        entries[id] = Entry(values: values)
    }
    func state(_ id: String) -> Entry {
        lock.lock(); defer { lock.unlock() }
        return entries[id]!
    }
    func read(_ id: String) -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        entries[id]!.reads += 1
        return entries[id]!.values
    }
    func rotate(_ id: String, values: [String: String], preserve: Bool, route: String) {
        lock.lock(); defer { lock.unlock() }
        entries[id]!.values.merge(values) { _, new in new }
        entries[id]!.epoch += 1
        entries[id]!.writes += 1
        entries[id]!.preserved = entries[id]!.preserved && preserve
        entries[id]!.sinkRoutes.append(route)
    }
    func manual(_ id: String, values: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        entries[id]!.values = values
        entries[id]!.epoch += 1
    }
    func remove(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        entries[id] = nil
    }
}
enum ProviderCredentialCache {
    static let shared = ProviderCredentialCacheAdapter()
    struct ProviderCredentialCacheAdapter: Sendable {
        func cheapCredentialStamp(for id: String) -> UInt64 { OfflineOAuthBytes.shared.state(id).epoch }
    }
}
enum ProviderKeychainHelper {
    static func loadOAuthString(instanceId: String, account: String) -> String? {
        fatalError("unexpected default Keychain read: offline manager requires injected read")
    }
    static func writeWorkBuddyOAuthRotation(_ values: [String: String], instanceId: String,
                                            preservesWorkBuddyCheckIn: Bool) {
        OfflineOAuthBytes.shared.rotate(instanceId, values: values,
            preserve: preservesWorkBuddyCheckIn, route: "production-default-persist -> FAKE ProviderKeychainHelper")
    }
}
enum WorkBuddyChinaOAuthFlow {
    /*@@WB_TOKEN@@*/
    enum FlowError: Error { case missingToken }
    @MainActor static func refreshToken(_ token: String, domain: String?, enterpriseID: String?,
                                        region: WorkBuddyRegion) async throws -> Token {
        fatalError("unexpected live refresh: offline manager requires injected transport")
    }
}
/*@@WB_GATE@@*/
/*@@ROTATION_RECEIPTS@@*/
@MainActor
/*@@WB_MANAGER@@*/
/*@@REQUEST_CONTEXT@@*/
/*@@CONSUMPTION@@*/
@MainActor
/*@@ENGINE@@*/
extension NativeBalanceRefreshCoordinator.Dependencies {
    @MainActor static var live: Self { fatalError("offline fixture never accesses shared live coordinator") }
}
/*@@WB_SUMMARY@@*/
/*@@TRAE_SUMMARY@@*/
@MainActor enum FixtureParser {
    /*@@LIVE_PARSE@@*/
}
enum TraeCheckInProtocol {
    /*@@WIRE_REPLY@@*/
    /*@@WIRE_FAILURE@@*/
}

struct RegressionFailure: Error, CustomStringConvertible {
    let description: String
}
@main struct NativeBalanceLiveRefreshRegression {
    @MainActor static var passed = 0
    @MainActor static var failed = 0
    @MainActor static var selectedCase: String? = nil
    static let epoch = Date(timeIntervalSince1970: 2_000_000_000)
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw RegressionFailure(description: message) }
    }
    @MainActor static func run(_ name: String, _ body: () async throws -> Void) async {
        if let selectedCase, name != selectedCase { return }
        do { try await body(); passed += 1; print("PASS runtime: \(name)") }
        catch { failed += 1; print("FAIL runtime: \(name): \(error)") }
    }
    static func parse(_ body: [String: Any]) throws -> TraeCreditSummary {
        try TraeCreditSummary.parse(.init(status: 200,
            data: JSONSerialization.data(withJSONObject: body)), now: epoch)
    }
    static func pack(_ endpoint: Int, expiry: TimeInterval? = nil) -> [String: Any] {
        var base: [String: Any] = ["available_endpoint": endpoint,
            "product_type": 0, "quota": ["credits_limit": 100]]
        if let expiry { base["end_time"] = expiry }
        return ["entitlement_base_info": base, "usage": ["credits_amount": 25]]
    }
    static func strictWB() async throws {
        for value in [true, false, -1, -0.5, "nan", "inf", NSNull(), ""] as [Any] {
            try expect(WorkBuddyCreditSummary.parse(["TotalCredits": value, "reward": 999])
                .remainingCredits == nil, "invalid WB amount accepted")
        }
        try expect(WorkBuddyCreditSummary.parse(["reward": 99]).remainingCredits == nil,
            "reward incorrectly supplied balance")
        try expect(WorkBuddyCreditSummary.parse(["TotalCredits": 0]).remainingCredits == 0,
            "zero lost")
        try expect(WorkBuddyCreditSummary.parse(["TotalCredits": " 1.25 "]).remainingCredits == 1.25,
            "documented WB numeric string lost")
    }
    static func strictTrae() async throws {
        for value in [true, -2, "1.25", NSNull()] as [Any] {
            let result = try parse(["balance_summary": [["source": 1, "total_balance": value]],
                "total_balance": 999])
            try expect(result.traeRemainingBalance == nil, "invalid TRAE source=1 fell back to combined")
        }
        let first = try parse(["balance_summary": [["source": 1, "total_balance": true],
            ["source": 1, "total_balance": 42]], "total_balance": 999])
        try expect(first.traeRemainingBalance == nil, "invalid FIRST source=1 skipped")
        let direct = try parse(["balance_summary": [["source": 0, "total_balance": 900],
            ["source": 1, "total_balance": 7]], "total_balance": 907])
        try expect(direct.traeRemainingBalance == .finite(7), "combined/Doubao amount leaked")
        let unlimited = try parse(["balance_summary": [["source": 1, "total_balance": -1]]])
        try expect(unlimited.traeRemainingBalance == .unlimited, "unlimited lost")
        do { _ = try parse(["credits": 500, "reward": 100])
            throw RegressionFailure(description: "status credits accepted as entitlement")
        } catch is TraeCheckInProtocol.Failure { }
    }
    static func validityBoundary() async throws {
        let expiry = epoch.timeIntervalSince1970 + 8
        let derived = try parse(["user_entitlement_pack_list": [pack(0, expiry: expiry), pack(1)]])
        try expect(derived.traeRemainingBalance == .finite(150), "pack balance must use complete endpoints")
        try expect(derived.balanceValidBefore == epoch.addingTimeInterval(8), "earliest pack expiry lost")
        let direct = try parse(["balance_summary": [["source": 1, "total_balance": 7]],
            "user_entitlement_pack_list": [pack(0, expiry: expiry)]])
        try expect(direct.balanceValidBefore == nil, "direct balance borrowed fallback expiry")
        var partial = pack(1)
        partial["usage"] = [:]
        let incomplete = try parse(["user_entitlement_pack_list": [pack(0), partial]])
        try expect(incomplete.traeRemainingBalance == nil, "partial fallback guessed zero")
    }

    // Scheduler scenarios and injected boundary fakes are below. No scenario
    // drives chat consumption by manually calling observeNativeBalance.
    @MainActor final class Rig {
        typealias C = NativeBalanceRefreshCoordinator
        var isShutdown = false
        struct Send { let instanceId: String; let index: Int; let authorization: String? }
        var date = epoch
        var generic: [String: UInt64] = ["a": 0, "b": 0]
        var native: [String: UInt64] = ["a": 0, "b": 0]
        var fingerprint: [String: Int] = ["a": 0, "b": 0]
        var prepareCalls = 0
        var validateCalls = 0
        var captureCalls = 0
        var holdPreparation = false
        var preparationFails = false
        var preparationCancels = false
        var renewalsRemaining = 0
        let rotationReceipts = WorkBuddyOAuthRotationReceipts()
        var preparationIdentities: [NativeBalanceConsumption] = []
        var preparationHook: (() -> Void)?
        var beginTickets: [UUID] = []
        var observationEvents: [(UUID, Double?)] = []
        var preparationWaiter: CheckedContinuation<Void, Error>?
        var sends: [Send] = []
        var network: [Int: CheckedContinuation<C.Reply, Error>] = [:]
        var sleepers: [(Date, CheckedContinuation<Void, Error>)] = []
        var tickets: [String: UUID] = [:]
        var amounts: [String: Double] = [:]
        var validBefore: [String: Date] = [:]
        var publications: [(String, Double?)] = []
        var registrations: [String: UUID] = [:]
        var unregistrations: [UUID] = []
        lazy var coordinator = C(dependencies: .init(
            context: { self.context($0) }, stamp: { self.generic[$0, default: 0] },
            capture: { self.capture($0, $1) }, current: { self.current($0) },
            prepare: { value in
                guard !self.isShutdown else { throw CancellationError() }
                self.prepareCalls += 1
                if self.holdPreparation {
                    try await withCheckedThrowingContinuation { self.preparationWaiter = $0 }
                }
                if self.preparationFails { throw URLError(.userAuthenticationRequired) }
                if self.preparationCancels { throw CancellationError() }
                self.preparationIdentities.append(value)
                if self.renewalsRemaining > 0 {
                    self.renewalsRemaining -= 1
                    // Boundary fake ONLY: a normal manager commit bumps the
                    // generic epoch, but preserves the captured native gate.
                    // Use extracted proof/receipt APIs; never attest a plain
                    // generic bump, another provider, or a native/config ABA.
                    guard case .workBuddy = value.context.kind, self.current(value) else {
                        throw CancellationError()
                    }
                    let before = ["fixture-epoch-\(value.credentialStamp)",
                        String(self.date.timeIntervalSince1970 + 100), "offline-refresh", "",
                        "cn", "offline-enterprise", "offline-user"]
                    self.generic[value.instanceId, default: 0] += 1
                    self.fingerprint[value.instanceId, default: 0] += 1
                    let next = self.generic[value.instanceId, default: 0]
                    var after = before
                    after[0] = "fixture-epoch-\(next)"
                    after[1] = String(self.date.timeIntervalSince1970 + 3600)
                    self.rotationReceipts.record(value.instanceId, before: value.credentialStamp, after: next)
                    guard C.permitsWorkBuddyRenewal(before: before, after: after, token: after[0],
                        oldStamp: value.credentialStamp, newStamp: next, now: self.date,
                        committedRotation: self.rotationReceipts.contains(value.instanceId,
                            before: value.credentialStamp, after: next)),
                        let renewed = self.capture(value.context, next), value.sameAccount(as: renewed)
                    else { throw CancellationError() }
                    self.preparationHook?()
                    return .workBuddyRenewed(renewed)
                }
                self.preparationHook?()
                var request = URLRequest(url: URL(string: "https://offline.invalid/" + value.instanceId)!)
                request.setValue("fixture-epoch-\(value.credentialStamp)", forHTTPHeaderField: "Authorization")
                return .ready(.init(request: request,
                    fingerprint: String(self.fingerprint[value.instanceId, default: 0])))
            }, validatePrepared: { value, prepared in
                self.validateCalls += 1
                return self.current(value) && prepared.fingerprint == String(self.fingerprint[value.instanceId, default: 0])
            }, transport: { request in
                guard !self.isShutdown else { throw CancellationError() }
                let index = self.sends.count
                let id = request.url!.lastPathComponent
                self.sends.append(Send(instanceId: id, index: index,
                    authorization: request.value(forHTTPHeaderField: "Authorization")))
                return try await withCheckedThrowingContinuation { self.network[index] = $0 }
            }, parse: FixtureParser.parse,
            begin: { value in
                let ticket = NativeBalanceObservation(instanceId: value.instanceId)
                self.tickets[value.instanceId] = ticket.id
                self.beginTickets.append(ticket.id)
                self.amounts[value.instanceId] = nil
                self.validBefore[value.instanceId] = nil
                return ticket
            }, observe: { ticket, amount, expiry in
                // This is ONLY an observation-sink fake, not QuotaStore runtime.
                // Accepted check-in tickets own publication over revoked reads.
                self.publications.append((ticket.instanceId, amount))
                self.observationEvents.append((ticket.id, amount))
                guard self.tickets[ticket.instanceId] == ticket.id else { return }
                self.amounts[ticket.instanceId] = amount
                self.validBefore[ticket.instanceId] = expiry
            }, register: { value, id, _ in
                self.registrations[value.instanceId] = id
                return true
            }, unregister: { value, id in
                self.unregistrations.append(id)
                if self.registrations[value.instanceId] == id { self.registrations[value.instanceId] = nil }
            }, now: { self.date }, sleep: { seconds in
                guard !self.isShutdown else { throw CancellationError() }
                try await withCheckedThrowingContinuation {
                    self.sleepers.append((self.date.addingTimeInterval(seconds), $0))
                }
            }), initiallyActive: true)
        init(kind: ProviderInstance.Kind = .workBuddyChina) {
            ProviderConfigStore.shared.instances = [ProviderInstance(id: "a", providerType: kind),
                                                    ProviderInstance(id: "b", providerType: kind)]
            NativeBalanceConfigurationGate.epochs = [:]
        }
        func context(_ id: String = "a") -> NativeBalanceRequestContext? {
            ProviderConfigStore.shared.instance(for: id).flatMap { NativeBalanceRequestContext.make(instance: $0) }
        }
        func capture(_ context: NativeBalanceRequestContext, _ stamp: UInt64?) -> NativeBalanceConsumption? {
            captureCalls += 1
            guard context.isCurrent, stamp == generic[context.instanceId, default: 0] else { return nil }
            let nativeStamp = FixtureStamp(instanceId: context.instanceId, generation: native[context.instanceId, default: 0])
            let fence: NativeBalanceCredentialFence
            switch context.kind {
            case .workBuddy: fence = .workBuddy(nativeStamp)
            case .trae(let configuration): fence = .trae(nativeStamp, configuration: configuration)
            }
            return .init(context: context, credentialStamp: stamp!, nativeFence: fence)
        }
        func current(_ value: NativeBalanceConsumption) -> Bool {
            guard let current = capture(value.context, generic[value.instanceId, default: 0]) else { return false }
            return current.sameIdentity(as: value)
        }
        func consumption(_ id: String = "a") -> NativeBalanceConsumption {
            coordinator.captureRequest(context: context(id), credentialStamp: generic[id, default: 0])!
        }
        func chatFinished(_ id: String = "a") { coordinator.requestFinished(consumption(id)) }
        func read(_ id: String = "a", forced: Bool = false) -> Task<QuotaRefreshResult, Never> {
            Task { @MainActor in await self.coordinator.refresh(instanceId: id, forced: forced, reason: "fixture") }
        }
        func advance(_ seconds: TimeInterval) {
            date = date.addingTimeInterval(seconds)
            let due = sleepers.filter { $0.0 <= date }
            sleepers.removeAll { $0.0 <= date }
            for (_, continuation) in due { continuation.resume() }
        }
        func reply(_ index: Int, remaining: Double = 7, body: [String: Any]? = nil, status: Int = 200) throws {
            let id = sends[index].instanceId
            let context = context(id)!
            let object: [String: Any]
            if let body { object = body }
            else {
                switch context.kind {
                case .workBuddy: object = ["code": 0, "data": ["TotalCredits": remaining]]
                case .trae: object = ["balance_summary": [["source": 1, "total_balance": remaining]]]
                }
            }
            guard let continuation = network.removeValue(forKey: index) else {
                throw RegressionFailure(description: "network continuation missing: \(index)")
            }
            continuation.resume(returning: .init(status: status, data: try JSONSerialization.data(withJSONObject: object)))
        }
        func fail(_ index: Int) {
            network.removeValue(forKey: index)?.resume(throwing: URLError(.timedOut))
        }
        func shutdown() {
            // Mark first: an already-created cancelled scheduler may enter its
            // fake sleep after this synchronous cleanup; never park it again.
            isShutdown = true
            coordinator.resignedActive()
            preparationWaiter?.resume(throwing: CancellationError())
            preparationWaiter = nil
            for continuation in network.values { continuation.resume(throwing: CancellationError()) }
            network.removeAll()
            for (_, continuation) in sleepers { continuation.resume(throwing: CancellationError()) }
            sleepers.removeAll()
        }
    }
    @MainActor static func drain(_ turns: Int = 80) async {
        for _ in 0..<turns { await Task.yield() }
    }
    @MainActor static func until(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<5000 {
            if condition() { return }
            await Task.yield()
        }
        throw RegressionFailure(description: "did not reach fake boundary: " + message)
    }
    @MainActor static func sent(_ rig: Rig, _ count: Int) async throws {
        try await until("send count \(count)") { rig.sends.count >= count }
    }
    @MainActor static func debounce(_ rig: Rig) async throws {
        try await until("debounce sleep installed") { !rig.sleepers.isEmpty }
        rig.advance(0.51)
        await drain()
    }

    @MainActor static func chatDirty() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let context = rig.context()!
        let token = rig.coordinator.captureRequest(context: context, credentialStamp: 0)!
        await drain()
        try expect(rig.sends.isEmpty && rig.prepareCalls == 0, "construction/capture triggered billing")
        rig.coordinator.requestFinished(token)
        await drain()
        try expect(rig.sends.isEmpty, "chat finish did not debounce")
        try await debounce(rig); try await sent(rig, 1)
        try rig.reply(0, remaining: 21)
        try await until("chat-driven publication") { rig.amounts["a"] == 21 }
    }
    @MainActor static func eligibility() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        for kind in [ProviderInstance.Kind.workBuddyChina, .workBuddyAI, .trae] {
            try expect(NativeBalanceRequestContext.make(instance: .init(id: "x", providerType: kind)) != nil,
                "canonical native provider missing")
        }
        for bad in [ProviderInstance(id: "x", providerType: .traeInternational),
                    ProviderInstance(id: "x", providerType: .openAI),
                    ProviderInstance(id: "x", isEnabled: false),
                    ProviderInstance(id: "x", credentialType: .apiKey),
                    ProviderInstance(id: "x", effectiveCustomBaseURL: "https://custom.invalid")] {
            try expect(NativeBalanceRequestContext.make(instance: bad) == nil, "ineligible native provider accepted")
        }
        try expect(rig.coordinator.captureRequest(context: rig.context(), credentialStamp: nil) == nil,
            "missing acquired generic stamp accepted")
        try expect(rig.coordinator.captureRequest(context: rig.context(), credentialStamp: 99) == nil,
            "stale acquired stamp accepted")
    }
    @MainActor static func pickerTTL() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.coordinator.refreshIfDue(instanceId: "a", reason: "picker")
        try await sent(rig, 1); try rig.reply(0)
        try await until("published") { rig.amounts["a"] != nil }
        await drain()
        let prepared = rig.prepareCalls
        for _ in 0..<20 { rig.coordinator.refreshIfDue(instanceId: "a", reason: "picker") }
        await drain()
        try expect(rig.sends.count == 1 && rig.prepareCalls == prepared,
            "TTL hit read credentials/prepared network")
        rig.advance(30.01)
        rig.coordinator.refreshIfDue(instanceId: "a", reason: "foreground-tick")
        try await sent(rig, 2); try rig.reply(1, remaining: 6)
        try await until("new TTL read") { rig.amounts["a"] == 6 }
    }
    @MainActor static func singleflight() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let first = rig.read(); try await sent(rig, 1)
        let second = rig.read(forced: true)
        let third = rig.read()
        await drain()
        try expect(rig.sends.count == 1 && rig.prepareCalls == 1, "waiters started duplicate native reads")
        try rig.reply(0)
        let a = await first.value, b = await second.value, c = await third.value
        try expect(a == .refreshed && b == .refreshed && c == .refreshed, "coalesced callers did not share result")
    }
    @MainActor static func duringReadDirty() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let first = rig.read(); try await sent(rig, 1)
        rig.chatFinished(); rig.chatFinished()
        try rig.reply(0, remaining: 50)
        _ = await first.value
        try await debounce(rig); try await sent(rig, 2)
        try rig.reply(1, remaining: 48)
        try await until("followup publication") { rig.amounts["a"] == 48 }
        await drain(); rig.advance(10); await drain()
        try expect(rig.sends.count == 2, "dirty coalescing duplicated followup or spun")
    }
    @MainActor static func dirtyBypassesTTL() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let first = rig.read(); try await sent(rig, 1); try rig.reply(0)
        _ = await first.value
        rig.chatFinished()
        try await debounce(rig); try await sent(rig, 2)
        try rig.reply(1, remaining: 3)
        try await until("dirty TTL bypass") { rig.amounts["a"] == 3 }
    }
    @MainActor static func backoff() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let first = rig.read(); try await sent(rig, 1); rig.fail(0)
        let failed = await first.value
        if case .failed = failed {} else { throw RegressionFailure(description: "network failure not reported") }
        let forceTask = rig.read(forced: true)
        await drain()
        try expect(rig.sends.count == 1, "force started read inside backoff")
        let forced = await forceTask.value
        if case .blocked(.backoff) = forced {} else { throw RegressionFailure(description: "force bypassed backoff") }
        rig.chatFinished(); try await debounce(rig)
        try expect(rig.sends.count == 1 && rig.prepareCalls == 1, "dirty bypassed failure backoff")
        rig.advance(29.5)
        rig.coordinator.refreshIfDue(instanceId: "a", reason: "tick")
        try await sent(rig, 2); rig.fail(1)
        await drain()
        let blocked = await rig.coordinator.refresh(instanceId: "a", forced: true, reason: "force")
        if case .blocked(.backoff(let until)) = blocked {
            try expect(until == rig.date.addingTimeInterval(60), "second failure backoff not escalated")
        } else { throw RegressionFailure(description: "second failure not gated") }
        rig.advance(59.9); await drain()
        try expect(rig.sends.count == 2, "failure retry loop scheduled itself")
    }
    @MainActor static func checkInLease() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let first = rig.read(); try await sent(rig, 1)
        let oldLease = rig.coordinator.beginCheckIn(instanceId: "a")
        let lease = rig.coordinator.beginCheckIn(instanceId: "a")
        // Accepted check-in completion at fake sink, NOT a chat trigger.
        rig.tickets["a"] = UUID(); rig.amounts["a"] = 99
        rig.chatFinished()
        let paused = await rig.coordinator.refresh(instanceId: "a", forced: true, reason: "during-checkin")
        try expect(paused == .superseded, "check-in did not pause readonly reads")
        try rig.reply(0, remaining: 1)
        _ = await first.value
        try expect(rig.amounts["a"] == 99, "pre-claim reply erased check-in result")
        rig.coordinator.endCheckIn(instanceId: "a", lease: oldLease)
        await drain(); rig.advance(1); await drain()
        try expect(rig.sends.count == 1, "stale endCheckIn released newer lease")
        rig.coordinator.endCheckIn(instanceId: "a", lease: lease)
        try await debounce(rig); try await sent(rig, 2)
        try rig.reply(1, remaining: 98)
        try await until("resumed dirty read") { rig.amounts["a"] == 98 }
    }
    @MainActor static func background() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let old = rig.read(); try await sent(rig, 1)
        rig.coordinator.resignedActive()
        rig.chatFinished()
        let blocked = await rig.coordinator.refresh(instanceId: "a", forced: true, reason: "background")
        try expect(blocked == .superseded, "background read allowed")
        try rig.reply(0, remaining: 1); _ = await old.value
        try expect(rig.amounts["a"] == nil, "late background result published")
        rig.coordinator.becameActive()
        try await debounce(rig); try await sent(rig, 2)
        try expect(rig.sends.allSatisfy { $0.instanceId == "a" }, "foreground queried unrelated instances")
        try rig.reply(1, remaining: 5)
        try await until("foreground restored dirty") { rig.amounts["a"] == 5 }
    }
    @MainActor static func configABA() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let captured = rig.consumption()
        let old = rig.read(); try await sent(rig, 1)
        // Simulate synchronous config gate revocation even when descriptor A returns.
        ProviderConfigStore.shared.instances[0].isEnabled = false
        NativeBalanceConfigurationGate.epochs["a"] = UUID()
        ProviderConfigStore.shared.instances[0].isEnabled = true
        NativeBalanceConfigurationGate.epochs["a"] = UUID()
        rig.coordinator.requestFinished(captured)
        try rig.reply(0, remaining: 1); _ = await old.value
        await drain()
        try expect(rig.amounts["a"] == nil && rig.sends.count == 1, "config ABA accepted old consumption/reply")
        let next = rig.read(); try await sent(rig, 2); try rig.reply(1)
        let result = await next.value
        try expect(result == .refreshed, "new config identity could not read")
    }
    @MainActor static func credentialABA() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let captured = rig.consumption()
        let old = rig.read(); try await sent(rig, 1)
        rig.generic["a", default: 0] += 2
        rig.native["a", default: 0] += 2
        rig.coordinator.requestFinished(captured)
        try rig.reply(0, remaining: 1); _ = await old.value
        await drain()
        try expect(rig.amounts["a"] == nil && rig.sends.count == 1, "credential ABA accepted old consumption/reply")
        let next = rig.read(); try await sent(rig, 2); try rig.reply(1)
        let result = await next.value
        try expect(result == .refreshed, "new credential identity could not read")
    }
    @MainActor static func externalFingerprint() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let old = rig.read(); try await sent(rig, 1)
        // Out-of-process credential tuple changed without a local gate notification.
        rig.fingerprint["a", default: 0] += 1
        try rig.reply(0, remaining: 1)
        let result = await old.value
        try expect(result == .superseded, "changed external tuple accepted")
        try expect(rig.amounts["a"] == nil && rig.validateCalls >= 2, "missing post-await fingerprint fence")
    }
    @MainActor static func crossInstance() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let a = rig.read("a"), b = rig.read("b")
        try await sent(rig, 2)
        let ai = rig.sends.first { $0.instanceId == "a" }!.index
        let bi = rig.sends.first { $0.instanceId == "b" }!.index
        rig.generic["a", default: 0] += 1
        try rig.reply(ai, remaining: 1); try rig.reply(bi, remaining: 9)
        _ = await a.value; _ = await b.value
        try expect(rig.amounts["a"] == nil && rig.amounts["b"] == 9,
            "one instance identity leaked/cancelled another")
    }
    @MainActor static func oldCleanup() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let old = rig.read(); try await sent(rig, 1)
        rig.generic["a", default: 0] += 1
        rig.native["a", default: 0] += 1
        let new = rig.read(); try await sent(rig, 2)
        let newRegistration = rig.registrations["a"]
        try rig.reply(0, remaining: 1); _ = await old.value
        let joiner = rig.read(); await drain()
        try expect(rig.sends.count == 2 && rig.registrations["a"] == newRegistration,
            "old cleanup cleared replacement flight/registration")
        try rig.reply(1, remaining: 8)
        let value = await new.value, joined = await joiner.value
        try expect(value == .refreshed && joined == .refreshed && rig.amounts["a"] == 8,
            "replacement flight result lost")
    }
    @MainActor static func cancelledWaiter() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let first = rig.read(); try await sent(rig, 1)
        let joiner = rig.read()
        let second = rig.read(); await drain()
        joiner.cancel(); await drain()
        try rig.reply(0, remaining: 8)
        let value = await second.value
        _ = await first.value; _ = await joiner.value
        try expect(value == .refreshed && rig.sends.count == 1 && rig.amounts["a"] == 8,
            "cancelled waiter cancelled shared readonly task")
    }
    @MainActor static func forcedTTL() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let first = rig.read(); try await sent(rig, 1); try rig.reply(0)
        _ = await first.value
        let forced = rig.read(forced: true)
        try await sent(rig, 2)
        try expect(rig.amounts["a"] == nil, "new read did not invalidate old amount")
        rig.fail(1); _ = await forced.value
        try expect(rig.amounts["a"] == nil, "failure resurrected stale amount")
    }
    @MainActor static func boundedBackoff() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        for (index, delay) in [30.0, 60, 120, 240, 300, 300].enumerated() {
            let task = rig.read(forced: true); try await sent(rig, index + 1)
            rig.fail(index); _ = await task.value
            let result = await rig.coordinator.refresh(instanceId: "a", forced: true, reason: "bounded")
            if case .blocked(.backoff(let until)) = result {
                try expect(until == rig.date.addingTimeInterval(delay), "backoff is not bounded/exponential")
            } else { throw RegressionFailure(description: "failure backoff missing") }
            rig.advance(delay + 0.01)
        }
        await drain()
        try expect(rig.sends.count == 6, "failure autonomously retried")
    }
    @MainActor static func schedulerValidity() async throws {
        let rig = Rig(kind: .trae); defer { rig.shutdown() }
        let first = rig.read(); try await sent(rig, 1)
        let expiry = rig.date.timeIntervalSince1970 + 8
        try rig.reply(0, body: ["user_entitlement_pack_list": [pack(0, expiry: expiry), pack(1)]])
        _ = await first.value
        try expect(rig.amounts["a"] == 150 && rig.validBefore["a"] == rig.date.addingTimeInterval(8),
            "scheduler lost real parser validity boundary")
        rig.advance(7.9)
        rig.coordinator.refreshIfDue(instanceId: "a", reason: "before-expiry")
        await drain(); try expect(rig.sends.count == 1, "fresh fallback ignored validity TTL")
        rig.advance(0.11)
        rig.coordinator.refreshIfDue(instanceId: "a", reason: "after-expiry")
        try await sent(rig, 2); try rig.reply(1, remaining: 11)
        try await until("expiry rerouted real read") { rig.amounts["a"] == 11 }
    }
    @MainActor static func parserEnvelope() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        for object in [["code": true, "data": ["TotalCredits": 9]],
                       ["code": 0, "data": ["TotalCredits": true]],
                       ["code": 0, "data": ["reward": 99]],
                       ["code": 1, "data": ["TotalCredits": 9]]] as [[String: Any]] {
            let reply = NativeBalanceRefreshCoordinator.Reply(status: 200,
                data: try JSONSerialization.data(withJSONObject: object))
            do { _ = try FixtureParser.parse(rig.context()!, reply, rig.date)
                throw RegressionFailure(description: "invalid WB envelope accepted")
            } catch is TraeCheckInProtocol.Failure { }
        }
        for status in [401, 403, 500] {
            let reply = NativeBalanceRefreshCoordinator.Reply(status: status,
                data: Data("{\"code\":0,\"data\":{\"TotalCredits\":9}}".utf8))
            do { _ = try FixtureParser.parse(rig.context()!, reply, rig.date)
                throw RegressionFailure(description: "error status supplied balance")
            } catch is TraeCheckInProtocol.Failure { }
        }
    }
    @MainActor static func staleConsumption() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let oldContext = rig.context()!
        let old = rig.consumption()
        rig.generic["a", default: 0] += 1
        rig.coordinator.requestFinished(old)
        NativeBalanceConfigurationGate.epochs["a"] = UUID()
        try expect(rig.coordinator.captureRequest(context: oldContext, credentialStamp: 1) == nil,
            "provider constructed before config ABA was re-stamped")
        await drain(); rig.advance(1); await drain()
        try expect(rig.sends.isEmpty && rig.prepareCalls == 0, "stale chat completion initiated read")
    }
    @MainActor static func nativeFenceABA() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let captured = rig.consumption()
        let old = rig.read(); try await sent(rig, 1)
        // Token value A->B->A represented by monotone native generation only;
        // the generic provider epoch and construction context remain unchanged.
        rig.native["a", default: 0] += 2
        rig.coordinator.requestFinished(captured)
        try rig.reply(0, remaining: 1)
        let oldResult = await old.value
        try expect(oldResult == .superseded && rig.amounts["a"] == nil, "native-only ABA passed generic fence")
        let next = rig.read(); try await sent(rig, 2); try rig.reply(1)
        let nextResult = await next.value
        try expect(nextResult == .refreshed, "native-only identity failed to replace old state")
    }
    @MainActor static func preparationIsFenced() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.amounts["a"] = 42; rig.holdPreparation = true
        let task = rig.read()
        try await until("fake preparation suspended") { rig.preparationWaiter != nil }
        try expect(rig.amounts["a"] == nil && rig.sends.isEmpty, "accepted read retained amount until token refresh")
        rig.generic["a", default: 0] += 1
        rig.native["a", default: 0] += 1
        rig.preparationWaiter!.resume(); rig.preparationWaiter = nil
        let value = await task.value
        try expect(value == .superseded && rig.sends.isEmpty && rig.amounts["a"] == nil,
            "identity changed during preparation still sent/published")
    }
    @MainActor static func preparationFailureClears() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.amounts["a"] = 42; rig.preparationFails = true
        let result = await rig.coordinator.refresh(instanceId: "a", forced: true, reason: "preparation-failure")
        if case .failed = result {} else { throw RegressionFailure(description: "preparation failure not reported") }
        try expect(rig.amounts["a"] == nil && rig.sends.isEmpty && rig.prepareCalls == 1,
            "credential preparation failure left stale amount or attempted billing")
    }
    @MainActor static func schedulerUnlimited() async throws {
        let rig = Rig(kind: .trae); defer { rig.shutdown() }
        let task = rig.read(); try await sent(rig, 1)
        try rig.reply(0, remaining: -1)
        let result = await task.value
        try expect(result == .refreshed && rig.amounts["a"] == -1,
            "real coordinator rejected strict TRAE unlimited sentinel")
    }
    @MainActor static func renewalAlone() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        let oldConsumption = rig.consumption()
        rig.renewalsRemaining = 1
        rig.chatFinished()
        // This is the ONLY trigger. No watcher, tick, auth callback or explicit read.
        try await debounce(rig); try await sent(rig, 1)
        try expect(rig.prepareCalls == 2 && rig.beginTickets.count == 2,
            "renewal did not recapture/reprepare with a new ticket")
        try expect(rig.beginTickets[0] != rig.beginTickets[1] &&
            rig.preparationIdentities[0].credentialStamp == 0 &&
            rig.preparationIdentities[1].credentialStamp == 1 &&
            rig.sends[0].authorization == "fixture-epoch-1",
            "old identity/token/ticket reused by renewal rescue")
        try expect(rig.observationEvents.contains { $0.0 == rig.beginTickets[0] && $0.1 == nil },
            "old observation was not retired exactly")
        rig.coordinator.requestFinished(oldConsumption)
        try rig.reply(0, remaining: 17)
        try await until("standalone renewal publication") { rig.amounts["a"] == 17 }
        await drain(); rig.advance(60); await drain()
        try expect(rig.sends.count == 1 && rig.prepareCalls == 2,
            "stale consumption or renewal caused another refresh")
        let amounts = rig.observationEvents.filter { $0.1 != nil }
        try expect(amounts.count == 1 && amounts[0].0 == rig.beginTickets[1],
            "old ticket published/re-stamped a response")
    }
    @MainActor static func continuousRenewal() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.renewalsRemaining = 20
        rig.chatFinished(); try await debounce(rig)
        try await until("two bounded preparations") { rig.prepareCalls >= 2 }
        await drain(); rig.advance(600); await drain()
        try expect(rig.prepareCalls == 2 && rig.beginTickets.count == 2 && rig.sends.isEmpty,
            "continuous renewal exceeded the one-recovery budget or sent stale identity")
        try expect(rig.amounts["a"] == nil && rig.registrations.isEmpty,
            "continuous renewal published/registered an old request")
    }
    @MainActor static func renewalRevocations() async throws {
        for change in ["config-ABA", "native-ABA", "unknown-generic", "background", "foreground-ABA", "checkin", "checkin-ABA"] {
            let rig = Rig(); defer { rig.shutdown() }
            rig.renewalsRemaining = 1
            rig.preparationHook = {
                switch change {
                case "config-ABA":
                    ProviderConfigStore.shared.instances[0].isEnabled = false
                    NativeBalanceConfigurationGate.epochs["a"] = UUID()
                    ProviderConfigStore.shared.instances[0].isEnabled = true
                    NativeBalanceConfigurationGate.epochs["a"] = UUID()
                case "native-ABA": rig.native["a", default: 0] += 2
                case "unknown-generic": rig.generic["a", default: 0] += 1
                case "background": rig.coordinator.resignedActive()
                case "foreground-ABA":
                    rig.coordinator.resignedActive(); rig.coordinator.becameActive()
                case "checkin": _ = rig.coordinator.beginCheckIn(instanceId: "a")
                default:
                    let lease = rig.coordinator.beginCheckIn(instanceId: "a")
                    rig.coordinator.endCheckIn(instanceId: "a", lease: lease)
                }
            }
            rig.chatFinished(); try await debounce(rig)
            await drain()
            try expect(rig.prepareCalls == 1 && rig.beginTickets.count == 1 && rig.sends.isEmpty,
                "renewal recovered across forbidden revocation: \(change)")
            try expect(rig.amounts["a"] == nil, "revocation accepted an old amount")
        }
    }
    @MainActor static func renewalOldReply() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.renewalsRemaining = 1
        rig.chatFinished(); try await debounce(rig); try await sent(rig, 1)
        rig.generic["a", default: 0] += 1
        try rig.reply(0, remaining: 888)
        try await until("old reply cleanup") { !rig.unregistrations.isEmpty }
        await drain(); rig.advance(60); await drain()
        try expect(rig.amounts["a"] == nil && rig.prepareCalls == 2 && rig.sends.count == 1,
            "old recovery reply was re-stamped/published or triggered generic recovery")
    }
    @MainActor static func renewalDirtyFollowup() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.renewalsRemaining = 1
        rig.chatFinished(); try await debounce(rig); try await sent(rig, 1)
        rig.chatFinished(); rig.chatFinished()
        try rig.reply(0, remaining: 30)
        try await until("recovery read publication") { rig.amounts["a"] == 30 }
        try await debounce(rig); try await sent(rig, 2)
        try rig.reply(1, remaining: 28)
        try await until("recovery dirty followup") { rig.amounts["a"] == 28 }
        await drain()
        let result = await rig.coordinator.refresh(instanceId: "a", forced: false, reason: "ttl-probe")
        if case .blocked(.tooSoon) = result {} else {
            throw RegressionFailure(description: "recovery/followup lost clean TTL")
        }
        try expect(rig.prepareCalls == 3 && rig.sends.count == 2,
            "consumption during rescue was lost or duplicated")
    }
    @MainActor static func renewalBackoff() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.chatFinished(); try await debounce(rig); try await sent(rig, 1)
        rig.fail(0); try await until("first failure cleanup") { !rig.unregistrations.isEmpty }
        await drain(); rig.advance(30.01)
        rig.renewalsRemaining = 1
        rig.chatFinished(); try await debounce(rig); try await sent(rig, 2)
        rig.fail(1)
        try await until("renewal failure cleanup") { rig.unregistrations.count == 2 }
        await drain()
        let result = await rig.coordinator.refresh(instanceId: "a", forced: true, reason: "backoff-probe")
        if case .blocked(.backoff(let until)) = result {
            try expect(until == rig.date.addingTimeInterval(60), "renewal reset failure backoff")
        } else { throw RegressionFailure(description: "renewal failure lost backoff") }
    }
    @MainActor static func cancellationNotRenewal() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.preparationCancels = true
        rig.chatFinished(); try await debounce(rig)
        await drain(); rig.advance(600); await drain()
        try expect(rig.prepareCalls == 1 && rig.beginTickets.count == 1 && rig.sends.isEmpty,
            "plain CancellationError granted renewal rescue")
    }
    @MainActor static func genericNotRenewal() async throws {
        let rig = Rig(); defer { rig.shutdown() }
        rig.holdPreparation = true
        rig.chatFinished(); try await debounce(rig)
        try await until("plain generic change during prepare") { rig.preparationWaiter != nil }
        // No manager rotation receipt and no native-gate change. This must not
        // become a typed renewal just because the request's generic epoch moved.
        rig.generic["a", default: 0] += 1
        rig.fingerprint["a", default: 0] += 1
        rig.preparationWaiter!.resume(); rig.preparationWaiter = nil
        await drain(); rig.advance(600); await drain()
        try expect(rig.prepareCalls == 1 && rig.beginTickets.count == 1 && rig.sends.isEmpty,
            "unattested generic change authorized a fresh flight")
    }
    @MainActor static func traeNotRenewal() async throws {
        let rig = Rig(kind: .trae); defer { rig.shutdown() }
        rig.renewalsRemaining = 1
        rig.chatFinished(); try await debounce(rig)
        await drain(); rig.advance(600); await drain()
        try expect(rig.prepareCalls == 1 && rig.beginTickets.count == 1 && rig.sends.isEmpty &&
            rig.generic["a"] == 0 && !rig.rotationReceipts.contains("a", before: 0, after: 1),
            "fixture emitted a WB rotation proof for TRAE")
    }
    @MainActor static func renewalProof() async throws {
        typealias C = NativeBalanceRefreshCoordinator
        let t = epoch.timeIntervalSince1970
        let before = ["old-offline-token", String(t + 100), "refresh-offline", String(t + 10000), "cn", "enterprise", "user"]
        var after = before; after[0] = "new-offline-token"; after[1] = String(t + 3600)
        func allowed(_ a: [String], _ b: [String], _ next: UInt64 = 1,
                     committed: Bool = true) -> Bool {
            C.permitsWorkBuddyRenewal(before: a, after: b, token: b[0], oldStamp: 0,
                newStamp: next, now: epoch, committedRotation: committed)
        }
        let receipts = WorkBuddyOAuthRotationReceipts()
        try expect(!receipts.contains("a", before: 0, after: 1), "receipt exists before rotation sink")
        receipts.record("a", before: 0, after: 1)
        try expect(receipts.contains("a", before: 0, after: 1) &&
            !receipts.contains("b", before: 0, after: 1) && !receipts.contains("a", before: 1, after: 2),
            "rotation receipt escaped its instance/exact generation pair")
        receipts.record("a", before: 1, after: 2)
        try expect(!receipts.contains("a", before: 0, after: 1), "old rotation receipt reused")
        try expect(!allowed(before, after, committed: false),
            "unexplained generic/tuple change without actual rotation commit authorized rescue")
        try expect(allowed(before, after), "known normal WB rotation rejected")
        try expect(!allowed(before, before), "unexplained generic bump treated as renewal")
        try expect(!allowed(before, after, 2), "multiple generic bumps treated as one safe rotation")
        for index in [4, 5, 6] {
            var changed = after; changed[index] = "different-account-or-origin"
            try expect(!allowed(before, changed), "account/origin identity change treated as renewal")
        }
        var notDue = before; notDue[1] = String(t + 1000)
        try expect(!allowed(notDue, after), "non-renewal-window credential change accepted")
        var accessOnly = before; accessOnly[2] = ""
        try expect(!allowed(accessOnly, after), "manual access-only change treated as renewal")
        var expiredRefresh = before; expiredRefresh[3] = String(t - 1)
        try expect(!allowed(expiredRefresh, after), "expired refresh accepted as renewal proof")
        var stale = after; stale[1] = before[1]
        try expect(!allowed(before, stale), "unchanged expiry accepted as renewal proof")
    }
    // These cases execute the extracted production manager, not a scheduler
    // prepare fake returning .workBuddyRenewed. Both callers share ONE instance.
    @MainActor final class ManagerRig {
        let id = "offline-manager-" + UUID().uuidString
        let gate = WorkBuddyOAuthCredentialGate()
        let bytes = OfflineOAuthBytes.shared
        let defaultSink: Bool
        var refreshCalls = 0
        var regionCalls = 0
        var pending: [Int: CheckedContinuation<WorkBuddyChinaOAuthFlow.Token, Error>] = [:]
        var tasks: [Task<String, Error>] = []
        var callers: [String] = []
        init(defaultSink: Bool = false) {
            self.defaultSink = defaultSink
            let t = epoch.timeIntervalSince1970
            bytes.seed(id, values: ["manual-oauth-token": "offline-old", "workbuddy-access-expiry": String(t + 100),
                "workbuddy-refresh-token": "offline-refresh", "workbuddy-refresh-expiry": String(t + 10000),
                "workbuddy-domain": "cn", "workbuddy-enterprise-id": "enterprise", "workbuddy-user-id": "user"])
        }
        lazy var manager: WorkBuddyChinaOAuthManager = {
            let bytes = self.bytes
            if defaultSink {
                // OMIT persist deliberately: execute the extracted production
                // default sink (cache stamps + raw fake write + real receipt).
                return WorkBuddyChinaOAuthManager(gate: gate, read: { bytes.read($0) },
                    region: { [unowned self] in self.region($0) }, refresh: { [unowned self] _, _, _, _ in try await self.refresh() }, now: { epoch })
            }
            return WorkBuddyChinaOAuthManager(gate: gate, read: { bytes.read($0) },
                persist: { id, values, preserve in
                    bytes.rotate(id, values: values, preserve: preserve, route: "injected-FAKE-persist")
                }, region: { [unowned self] in self.region($0) }, refresh: { [unowned self] _, _, _, _ in try await self.refresh() }, now: { epoch })
        }()
        func region(_ key: String) -> WorkBuddyRegion? {
            precondition(key == id)
            regionCalls += 1
            return .china
        }
        func refresh() async throws -> WorkBuddyChinaOAuthFlow.Token {
            refreshCalls += 1
            let call = refreshCalls
            // Intentionally ignores cancellation until released: stale commits
            // must be rejected by the real gate, not by a helpful transport.
            return try await withCheckedThrowingContinuation { pending[call] = $0 }
        }
        func start(_ caller: String) -> Task<String, Error> {
            callers.append(caller)
            let result = Task { try await self.manager.validAccessToken(instanceId: self.id) }
            tasks.append(result)
            return result
        }
        func finishAll() {
            let held = pending; pending.removeAll()
            let token = WorkBuddyChinaOAuthFlow.Token(accessToken: "offline-fresh", refreshToken: "offline-refresh-new",
                expiresIn: 3600, expiresAt: nil, refreshExpiresIn: 20000, refreshExpiresAt: nil,
                domain: "cn", tokenType: "Bearer")
            for continuation in held.values { continuation.resume(returning: token) }
        }
        func shutdown() async {
            // Cancel callers and invalidate the REAL gate before draining any
            // uncooperative refresh continuation. Await every tracked caller;
            // only then can in-memory bytes and unowned adapters be released.
            for task in tasks { task.cancel() }
            gate.invalidate(instanceId: id)
            let held = pending; pending.removeAll()
            for continuation in held.values { continuation.resume(throwing: CancellationError()) }
            for task in tasks { _ = await task.result }
            tasks.removeAll()
            bytes.remove(id)
        }
        func state() -> OfflineOAuthBytes.Entry { gate.snapshot(instanceId: id) { bytes.state(id) }.1 }
        func tuple() -> [String] {
            let values = state().values
            return WorkBuddyChinaOAuthManager.credentialAccounts.map { values[$0] ?? "" }
        }
        func manual(_ values: [String: String]) { gate.mutate(instanceId: id) { bytes.manual(id, values: values) } }
        func joined() async throws {
            // Owner is suspended in refresh. The second caller must complete
            // its off-main snapshot AND post-snapshot region fence before release.
            // At that point it cannot get a cached token (old expiry is due).
            try await until("both manager callers passed snapshot/region fences") {
                self.state().reads >= 2 && self.regionCalls >= 5
            }
            await drain()
        }
    }
    @MainActor static func withManagerRig(defaultSink: Bool = false,
        _ body: (ManagerRig) async throws -> Void) async throws {
        let h = ManagerRig(defaultSink: defaultSink)
        do { try await body(h) }
        catch { await h.shutdown(); throw error }
        await h.shutdown()
    }
    static func isToken(_ result: Result<String, Error>, _ token: String = "offline-fresh") -> Bool {
        if case .success(let value) = result { return value == token }; return false
    }
    static func isCancellation(_ result: Result<String, Error>) -> Bool {
        if case .failure(let error) = result { return error is CancellationError }; return false
    }
    @MainActor static func managerConcurrent() async throws {
        // Exercise both ownership orders: the billing-first bug used to commit
        // before chat and make chat's independent-manager compare fail.
        for owners in [["chat", "billing"], ["billing", "chat"]] {
            try await withManagerRig { h in
            let stamp = h.gate.stamp(instanceId: h.id)
            let first = h.start(owners[0])
            try await until("owner refresh held") { h.pending.count == 1 }
            let second = h.start(owners[1])
            try await h.joined()
            let beforeReleaseCalls = h.refreshCalls
            h.finishAll()
            let a = await first.result, b = await second.result
            try expect(beforeReleaseCalls == 1 && h.refreshCalls == 1 && h.state().writes == 1,
                "chat/billing did not share exactly one refresh and atomic persist")
            try expect(isToken(a) && isToken(b), "chat or billing lost the renewed token")
            try expect(h.gate.isCurrent(stamp) && h.state().preserved && h.state().epoch == 1,
                "implicit renewal reset native epoch/check-in or wrote twice")
            try expect(h.state().values["workbuddy-refresh-token"] == "offline-refresh-new" &&
                h.state().sinkRoutes == ["injected-FAKE-persist"], "rotation fields or injected sink wrong")
            try expect(!WorkBuddyChinaOAuthManager.rotationReceipts.contains(h.id, before: 0, after: 1),
                "injected persist forged a production-default receipt")
            }
        }
    }
    @MainActor static func managerCancelWaiter() async throws {
        try await withManagerRig { h in
        let survivor = h.start("chat-owner")
        try await until("owner held") { h.pending.count == 1 }
        let waiter = h.start("billing-waiter")
        try await h.joined()
        waiter.cancel(); await drain(); h.finishAll()
        let survived = await survivor.result, cancelled = await waiter.result
        try expect(isToken(survived) && isCancellation(cancelled) && h.refreshCalls == 1 && h.state().writes == 1,
            "cancelled billing waiter destroyed chat's shared refresh")
        }
    }
    @MainActor static func managerCancelOwner() async throws {
        try await withManagerRig { h in
        let owner = h.start("billing-owner")
        try await until("owner held") { h.pending.count == 1 }
        let survivor = h.start("chat-waiter")
        try await h.joined()
        owner.cancel(); await drain(); h.finishAll()
        let cancelled = await owner.result, survived = await survivor.result
        try expect(isCancellation(cancelled) && isToken(survived) && h.refreshCalls == 1 && h.state().writes == 1,
            "cancelled owner destroyed surviving chat waiter")
        }
    }
    @MainActor static func managerDefaultReceipt() async throws {
        try await withManagerRig(defaultSink: true) { h in
        let before = h.tuple(), oldStamp = h.gate.stamp(instanceId: h.id)
        let billing = h.start("billing")
        try await until("default persist owner held") { h.pending.count == 1 }
        let chat = h.start("chat")
        try await h.joined()
        h.finishAll()
        let a = await billing.result, b = await chat.result
        let receipt = WorkBuddyChinaOAuthManager.rotationReceipts
        try expect(isToken(a) && isToken(b) && h.refreshCalls == 1 && h.state().writes == 1,
            "default sink concurrent renewal failed")
        try expect(receipt.contains(h.id, before: 0, after: 1) &&
            !receipt.contains(h.id, before: 1, after: 2) && !receipt.contains(h.id + "-other", before: 0, after: 1),
            "production default persist did not record exact instance/stamp receipt")
        try expect(h.state().sinkRoutes == ["production-default-persist -> FAKE ProviderKeychainHelper"] &&
            h.state().epoch == 1 && h.state().preserved && h.gate.isCurrent(oldStamp),
            "production DEFAULT persist path was replaced or rotation lost atomic native generation")
        let after = h.tuple()
        try expect(NativeBalanceRefreshCoordinator.permitsWorkBuddyRenewal(before: before, after: after,
            token: "offline-fresh", oldStamp: 0, newStamp: 1, now: epoch,
            committedRotation: receipt.contains(h.id, before: 0, after: 1)),
            "real default-sink receipt cannot prove a normal renewal")
        let original = h.state().values
        var other = original; other["manual-oauth-token"] = "offline-manual-other"
        h.manual(other); h.manual(original)
        try expect(!receipt.contains(h.id, before: 1, after: 3) && !receipt.contains(h.id, before: 2, after: 3),
            "stale genuine receipt authorized later manual ABA")
        }
    }
    @MainActor static func managerManualABA() async throws {
        try await withManagerRig(defaultSink: true) { h in
        let original = h.state().values, oldStamp = h.gate.stamp(instanceId: h.id)
        var other = original; other["manual-oauth-token"] = "offline-manual-other"
        h.manual(other); h.manual(original)
        let receipts = WorkBuddyChinaOAuthManager.rotationReceipts
        try expect(h.state().epoch == 2 && h.state().writes == 0 && !h.gate.isCurrent(oldStamp),
            "manual ABA fixture did not advance both native/generic fences")
        try expect(!receipts.contains(h.id, before: 0, after: 1) && !receipts.contains(h.id, before: 1, after: 2),
            "manual ABA forged a default-sink rotation receipt")
        let task = h.start("billing-after-manual-ABA")
        try await until("post-ABA real refresh held") { h.pending.count == 1 }
        h.finishAll(); let result = await task.result
        try expect(isToken(result) && h.state().writes == 1 &&
            receipts.contains(h.id, before: 2, after: 3) && !receipts.contains(h.id, before: 0, after: 1),
            "normal renewal after manual ABA did not retain exact receipt pair")
        }
    }
    @MainActor static func main() async {
        if CommandLine.arguments.count > 1 {
            guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--case" else { exit(2) }
            selectedCase = CommandLine.arguments[2]
        }
        await run("chat finish debounces real scheduler", chatDirty)
        await run("construction context canonical eligibility", eligibility)
        await run("picker TTL avoids credential preparation", pickerTTL)
        await run("singleflight coalesces native callers", singleflight)
        await run("read overlapping consumption follows up", duringReadDirty)
        await run("dirty bypasses success TTL", dirtyBypassesTTL)
        await run("dirty and forced respect failure backoff", backoff)
        await run("checkin exact lease revokes preclaim read", checkInLease)
        await run("background lease rejects late completion", background)
        await run("config ABA rejects old completion", configABA)
        await run("credential ABA rejects old completion", credentialABA)
        await run("external fingerprint change rejects reply", externalFingerprint)
        await run("instances refresh independently", crossInstance)
        await run("old cleanup preserves replacement flight", oldCleanup)
        await run("cancelled waiter preserves shared task", cancelledWaiter)
        await run("forced TTL clears old amount on failure", forcedTTL)
        await run("bounded backoff never self retries", boundedBackoff)
        await run("scheduler retains strict parser validity", schedulerValidity)
        await run("real WB parser rejects invalid amounts", strictWB)
        await run("real TRAE parser rejects combined guesses", strictTrae)
        await run("real TRAE parser retains pack expiry", validityBoundary)
        await run("production parser envelope and status", parserEnvelope)
        await run("stale consumption cannot trigger billing", staleConsumption)
        await run("renewal alone rescues dirty read", renewalAlone)
        await run("continuous renewal recovery is bounded", continuousRenewal)
        await run("renewal respects all revocation fences", renewalRevocations)
        await run("renewal rejects old reply without restamping", renewalOldReply)
        await run("renewal retains overlapping dirty generation", renewalDirtyFollowup)
        await run("renewal preserves failure backoff", renewalBackoff)
        await run("cancellation is not a renewal permit", cancellationNotRenewal)
        await run("generic bump is not a renewal permit", genericNotRenewal)
        await run("TRAE cannot attest WB renewal", traeNotRenewal)
        await run("renewal proof rejects unexplained generic changes", renewalProof)
        await run("native-only ABA rejects old completion", nativeFenceABA)
        await run("preparation is fenced before send", preparationIsFenced)
        await run("preparation failure clears old amount", preparationFailureClears)
        await run("scheduler accepts TRAE unlimited", schedulerUnlimited)
        await run("real manager coalesces chat and billing renewal", managerConcurrent)
        await run("real manager cancelled waiter preserves survivor", managerCancelWaiter)
        await run("real manager cancelled owner preserves survivor", managerCancelOwner)
        await run("real manager default persist records renewal receipt", managerDefaultReceipt)
        await run("real manager manual ABA cannot forge receipt", managerManualABA)
        print("SUMMARY runtime: \(passed) PASS, \(failed) FAIL")
        if passed + failed == 0 { exit(2) }
        if failed > 0 { exit(1) }
    }
}
