import Foundation
import CryptoKit
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Provider-construction fence. Creating this value never opens Keychain or a store.
struct NativeBalanceRequestContext: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case workBuddy(WorkBuddyRegion)
        case trae(configuration: UUID)
    }
    let descriptor: QuotaInstanceDescriptor
    let configuration: UUID
    let kind: Kind
    var instanceId: String { descriptor.instanceId }

    @MainActor static func make(instance: ProviderInstance) -> Self? {
        guard instance.isEnabled, instance.credentialType == .oauth,
              instance.effectiveCustomBaseURL == nil else { return nil }
        let kind: Kind
        switch instance.providerType {
        case .workBuddyChina: kind = .workBuddy(.china)
        case .workBuddyAI: kind = .workBuddy(.international)
        case .trae:
            guard let generation = TraeCheckInConfigurationGate.shared.generation(for: instance.traeCheckInConfiguration)
            else { return nil }
            kind = .trae(configuration: generation)
        default: return nil
        }
        return Self(descriptor: QuotaStore.descriptor(for: instance),
                    configuration: NativeBalanceConfigurationGate.generation(instance.id), kind: kind)
    }

    @MainActor var isCurrent: Bool {
        guard let instance = ProviderConfigStore.shared.instance(for: instanceId) else { return false }
        return Self.make(instance: instance) == self
    }
}

/// Immutable send-boundary value: never contains token bytes or a response-time stamp.
struct NativeBalanceConsumption: @unchecked Sendable {
    let context: NativeBalanceRequestContext
    let credentialStamp: UInt64
    let nativeFence: NativeBalanceCredentialFence
    var instanceId: String { context.instanceId }

    /// Renewal keeps the native account/configuration fence, NOT the generic epoch.
    func sameAccount(as other: Self) -> Bool {
        guard context == other.context else { return false }
        switch (nativeFence, other.nativeFence) {
        case (.workBuddy(let a), .workBuddy(let b)): return a == b
        case (.trae(let a, let ac), .trae(let b, let bc)): return a == b && ac == bc
        default: return false
        }
    }

    func sameIdentity(as other: Self) -> Bool {
        credentialStamp == other.credentialStamp && sameAccount(as: other)
    }
}

/// Foreground-only, memory-only owner of independent read-only native billing reads.
/// QuotaStore selects instances; this class never scans all configured providers.
@MainActor
final class NativeBalanceRefreshCoordinator {
    static let shared = NativeBalanceRefreshCoordinator(dependencies: .live)

    struct Prepared: Sendable {
        let request: URLRequest
        /// Digest of the complete native tuple, including token and manual override.
        /// Kept only for the lifetime of this request; catches out-of-process changes.
        let fingerprint: String
    }
    /// Only the WB adapter may attest a normal renewal. This carries no request,
    /// token or observation; the scheduler MUST recapture and prepare from scratch.
    enum Preparation: Sendable {
        case ready(Prepared)
        case workBuddyRenewed(NativeBalanceConsumption)
    }
    /// Conservative evidence for the existing WB manager's atomic rotation sink.
    /// Explicit tuple writes advance the native gate; an unrelated generic bump
    /// alone cannot satisfy this proof. Reject multiple bumps and identity fields
    /// changing, even if they would otherwise be a usable token.
    static func permitsWorkBuddyRenewal(before: [String], after: [String], token: String,
                                       oldStamp: UInt64, newStamp: UInt64, now: Date,
                                       committedRotation: Bool) -> Bool {
        guard committedRotation, oldStamp < UInt64.max, newStamp == oldStamp + 1,
              before.count == 7, after.count == 7,
              !before[0].isEmpty, !before[2].isEmpty, !after[2].isEmpty,
              after[0] == token, !token.isEmpty, token != before[0],
              token.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }),
              Array(before[4...6]) == Array(after[4...6]),
              let oldExpiry = TimeInterval(before[1]), oldExpiry.isFinite,
              oldExpiry <= now.timeIntervalSince1970 + 300,
              let newExpiry = TimeInterval(after[1]), newExpiry.isFinite,
              newExpiry > max(oldExpiry, now.timeIntervalSince1970) else { return false }
        if !before[3].isEmpty {
            guard let expiry = TimeInterval(before[3]), expiry.isFinite,
                  expiry > now.timeIntervalSince1970 else { return false }
        }
        return true
    }
    struct Reply: Sendable {
        let status: Int
        let data: Data
    }
    struct Balance: Sendable {
        let remaining: Double
        var validBefore: Date? = nil
    }
    /// Every suspension and side effect of the production scheduler is injectable.
    /// Tests can run the real coordinator without Keychain, URLSession or singletons.
    struct Dependencies {
        var context: @MainActor (String) -> NativeBalanceRequestContext?
        var stamp: @MainActor (String) -> UInt64
        var capture: @MainActor (NativeBalanceRequestContext, UInt64?) -> NativeBalanceConsumption?
        var current: @MainActor (NativeBalanceConsumption) -> Bool
        var prepare: @MainActor (NativeBalanceConsumption) async throws -> Preparation
        var validatePrepared: @MainActor (NativeBalanceConsumption, Prepared) async throws -> Bool
        var transport: @MainActor (URLRequest) async throws -> Reply
        var parse: @MainActor (NativeBalanceRequestContext, Reply, Date) throws -> Balance
        var begin: @MainActor (NativeBalanceConsumption) -> NativeBalanceObservation?
        var observe: @MainActor (NativeBalanceObservation, Double?, Date?) -> Void
        var register: @MainActor (NativeBalanceConsumption, UUID, Task<QuotaRefreshResult, Never>) async -> Bool
        var unregister: @MainActor (NativeBalanceConsumption, UUID) async -> Void
        var now: @MainActor () -> Date
        var sleep: @MainActor (TimeInterval) async throws -> Void
    }
    private final class State {
        let identity: NativeBalanceConsumption
        var dirty: UInt64 = 0
        var clean: UInt64 = 0
        var freshUntil: Date?
        var failures = 0
        var retryAfter: Date?
        init(_ identity: NativeBalanceConsumption) { self.identity = identity }
    }
    private struct Flight {
        let id: UUID
        let lease: UUID
        let identity: NativeBalanceConsumption
        let generation: UInt64
        let task: Task<QuotaRefreshResult, Never>
        var ticket: NativeBalanceObservation?
    }
    private struct Scheduled {
        let id: UUID
        let task: Task<Void, Never>
    }
    private let dependencies: Dependencies
    private var states: [String: State] = [:]
    private var flights: [String: Flight] = [:]
    private var scheduled: [String: Scheduled] = [:]
    private var checkIns: [String: UUID] = [:]
    private var foregroundLease: UUID?
    private let successTTL: TimeInterval = 30
    private let debounce: TimeInterval = 0.5

    init(dependencies: Dependencies, initiallyActive: Bool = false) {
        self.dependencies = dependencies
        self.foregroundLease = initiallyActive ? UUID() : nil
    }

    func captureRequest(context: NativeBalanceRequestContext?, credentialStamp: UInt64?) -> NativeBalanceConsumption? {
        guard let context else { return nil }
        return dependencies.capture(context, credentialStamp)
    }

    /// Call on an unconditional MainActor hop even if the chat task was cancelled.
    /// The caller must have actually attempted a transport send.
    func requestFinished(_ consumption: NativeBalanceConsumption) {
        guard dependencies.current(consumption) else { return }
        let state = state(for: consumption)
        state.dirty &+= 1
        schedule(consumption.instanceId, delay: debounce)
    }

    func refreshIfDue(instanceId: String, reason: String) {
        guard foregroundLease != nil, checkIns[instanceId] == nil,
              let identity = currentIdentity(instanceId) else { return }
        let state = state(for: identity)
        guard decision(state, forced: false) == .allowed else { return }
        schedule(instanceId, delay: 0)
    }

    func refresh(instanceId: String, forced: Bool, reason: String) async -> QuotaRefreshResult {
        guard foregroundLease != nil, checkIns[instanceId] == nil else { return .superseded }
        guard let identity = currentIdentity(instanceId) else { return .unsupported }
        let state = state(for: identity)
        if let flight = flights[instanceId], flight.identity.sameIdentity(as: identity) {
            // Deliberately no cancellation handler: a waiter never owns the shared task.
            return await flight.task.value
        }
        let gate = decision(state, forced: forced)
        guard gate == .allowed else { return .blocked(gate) }
        cancelScheduled(instanceId)
        guard let lease = foregroundLease else { return .superseded }
        return await start(identity, state: state, lease: lease, allowPreparationRecovery: true)
    }

    private func start(_ identity: NativeBalanceConsumption, state: State, lease: UUID,
                       allowPreparationRecovery: Bool) async -> QuotaRefreshResult {
        let instanceId = identity.instanceId
        let id = UUID(), generation = state.dirty
        let task = Task { @MainActor in
            // Install flight before any injected synchronous completion can run.
            await Task.yield()
            return await self.perform(identity, id: id, lease: lease, generation: generation,
                                      allowPreparationRecovery: allowPreparationRecovery)
        }
        flights[instanceId] = Flight(id: id, lease: lease, identity: identity,
                                     generation: generation, task: task)
        return await task.value
    }

    func becameActive() {
        guard foregroundLease == nil else { return }
        foregroundLease = UUID()
        // Only consumption/revocation already recorded here is resumed. Selection
        // of clean/never-seen accounts remains exclusively QuotaStore's job.
        for (id, state) in states where state.dirty != state.clean {
            schedule(id, delay: debounce)
        }
    }

    func resignedActive() {
        foregroundLease = nil
        for id in Array(scheduled.keys) { cancelScheduled(id) }
        for id in Array(flights.keys) { revoke(id) }
    }

    @discardableResult
    func beginCheckIn(instanceId: String) -> UUID {
        let lease = UUID()
        checkIns[instanceId] = lease
        cancelScheduled(instanceId)
        revoke(instanceId)
        return lease
    }

    func endCheckIn(instanceId: String, lease: UUID) {
        guard checkIns[instanceId] == lease else { return }
        checkIns[instanceId] = nil
        if let state = states[instanceId], state.dirty != state.clean {
            schedule(instanceId, delay: debounce)
        }
    }

    private func currentIdentity(_ id: String) -> NativeBalanceConsumption? {
        guard let context = dependencies.context(id) else { return nil }
        return dependencies.capture(context, dependencies.stamp(id))
    }
    private func state(for identity: NativeBalanceConsumption) -> State {
        let id = identity.instanceId
        if let state = states[id], state.identity.sameIdentity(as: identity) { return state }
        cancelScheduled(id)
        revoke(id)
        let state = State(identity)
        states[id] = state
        return state
    }
    private func decision(_ state: State, forced: Bool) -> QuotaRefreshDecision {
        let now = dependencies.now()
        if let until = state.retryAfter, until > now { return .backoff(until: until) }
        if !forced, state.dirty == state.clean, let until = state.freshUntil, until > now {
            return .tooSoon(until: until)
        }
        return .allowed
    }
    private func schedule(_ id: String, delay: TimeInterval) {
        guard foregroundLease != nil, checkIns[id] == nil, scheduled[id] == nil,
              flights[id] == nil else { return }
        let token = UUID(), sleep = dependencies.sleep
        let task = Task { @MainActor in
            do { if delay > 0 { try await sleep(delay) } } catch { return }
            guard !Task.isCancelled, self.scheduled[id]?.id == token else { return }
            self.scheduled[id] = nil
            _ = await self.refresh(instanceId: id, forced: false, reason: "native-pending")
        }
        scheduled[id] = Scheduled(id: token, task: task)
    }
    private func cancelScheduled(_ id: String) {
        scheduled.removeValue(forKey: id)?.task.cancel()
    }
    private func revoke(_ id: String) {
        guard let flight = flights.removeValue(forKey: id) else { return }
        flight.task.cancel()
        // Exact old ticket only: never erase a newer check-in's publication.
        if let ticket = flight.ticket { dependencies.observe(ticket, nil, nil) }
        if let state = states[id], state.identity.sameIdentity(as: flight.identity) {
            state.dirty &+= 1
        }
    }
    private func valid(_ identity: NativeBalanceConsumption, id: UUID, lease: UUID) -> Bool {
        !Task.isCancelled && foregroundLease == lease && checkIns[identity.instanceId] == nil
            && flights[identity.instanceId]?.id == id && dependencies.current(identity)
    }
    private func requireValid(_ identity: NativeBalanceConsumption, id: UUID, lease: UUID) throws {
        guard valid(identity, id: id, lease: lease) else { throw CancellationError() }
    }

    /// Deliberately NOT valid(old): old generic identity remains invalid forever.
    /// The only relaxation is permission to construct a NEW flight on a freshly
    /// captured identity, before any transport/registration has occurred.
    private func recoveryIdentity(_ old: NativeBalanceConsumption, renewed: NativeBalanceConsumption,
                                  id: UUID, lease: UUID) -> NativeBalanceConsumption? {
        guard !Task.isCancelled, foregroundLease == lease, checkIns[old.instanceId] == nil,
              flights[old.instanceId]?.id == id,
              case .workBuddy = old.context.kind,
              old.credentialStamp < UInt64.max,
              renewed.credentialStamp == old.credentialStamp + 1,
              old.sameAccount(as: renewed),
              let fresh = currentIdentity(old.instanceId), fresh.sameIdentity(as: renewed),
              dependencies.current(fresh) else { return nil }
        return fresh
    }

    private func perform(_ identity: NativeBalanceConsumption, id: UUID, lease: UUID,
                         generation: UInt64, allowPreparationRecovery: Bool) async -> QuotaRefreshResult {
        let instanceId = identity.instanceId
        var renewed: NativeBalanceConsumption?
        var registered = false
        var succeeded = false
        var result: QuotaRefreshResult = .superseded
        do {
            try requireValid(identity, id: id, lease: lease)
            // Reserve one exact observation for this accepted read, immediately
            // hiding an old amount even if credential preparation fails. It is
            // never replaced/re-stamped after any suspension or at response time.
            guard let ticket = dependencies.begin(identity) else { throw CancellationError() }
            flights[instanceId]?.ticket = ticket
            states[instanceId]?.freshUntil = nil
            try requireValid(identity, id: id, lease: lease)
            let prepared: Prepared
            switch try await dependencies.prepare(identity) {
            case .ready(let value): prepared = value
            case .workBuddyRenewed(let fresh):
                renewed = fresh
                throw CancellationError() // no old request/token/ticket may proceed
            }
            try requireValid(identity, id: id, lease: lease)
            guard let task = flights[instanceId]?.task else { throw CancellationError() }
            registered = await dependencies.register(identity, id, task)
            try requireValid(identity, id: id, lease: lease)
            guard registered, try await dependencies.validatePrepared(identity, prepared) else {
                throw CancellationError()
            }
            try requireValid(identity, id: id, lease: lease)
            // The reserved ticket and SAME validated credential tuple now own
            // this actual send; no request-time epoch is regenerated here.
            let reply = try await dependencies.transport(prepared.request)
            try requireValid(identity, id: id, lease: lease)
            guard try await dependencies.validatePrepared(identity, prepared) else { throw CancellationError() }
            try requireValid(identity, id: id, lease: lease)
            let balance = try dependencies.parse(identity.context, reply, dependencies.now())
            try requireValid(identity, id: id, lease: lease)
            let allowsUnlimited: Bool
            if case .trae = identity.context.kind { allowsUnlimited = balance.remaining == -1 }
            else { allowsUnlimited = false }
            guard balance.remaining.isFinite, balance.remaining >= 0 || allowsUnlimited,
                  balance.validBefore.map({ $0 > dependencies.now() }) ?? true else {
                throw TraeCheckInProtocol.Failure.invalidResponse
            }
            dependencies.observe(ticket, balance.remaining, balance.validBefore)
            if let state = states[instanceId], state.identity.sameIdentity(as: identity) {
                // Never mark a newer consumption generation clean.
                state.clean = generation
                state.failures = 0
                state.retryAfter = nil
                let ttl = dependencies.now().addingTimeInterval(successTTL)
                state.freshUntil = balance.validBefore.map { min($0, ttl) } ?? ttl
            }
            succeeded = true
            result = .refreshed
        } catch {
            if valid(identity, id: id, lease: lease) {
                if let ticket = flights[instanceId]?.ticket { dependencies.observe(ticket, nil, nil) }
                if !(error is CancellationError) {
                    if let state = states[instanceId], state.identity.sameIdentity(as: identity) {
                        state.failures = min(state.failures + 1, 5)
                        let delay = min(300.0, 30.0 * pow(2.0, Double(state.failures - 1)))
                        state.retryAfter = dependencies.now().addingTimeInterval(delay)
                        state.freshUntil = nil
                    }
                    result = .failed(Self.quotaError(error, now: dependencies.now()))
                }
            }
        }
        // A typed prepare-only renewal may rescue an already dirty read ONCE.
        // Keep all generations/backoff, but retire the exact old ticket and create
        // a new flight, identity, preparation and observation. No broad error retry.
        if let renewed, allowPreparationRecovery, !registered,
           let state = states[instanceId], state.identity.sameIdentity(as: identity),
           state.dirty != state.clean,
           let fresh = recoveryIdentity(identity, renewed: renewed, id: id, lease: lease) {
            if let ticket = flights[instanceId]?.ticket { dependencies.observe(ticket, nil, nil) }
            flights[instanceId] = nil
            let replacement = State(fresh)
            replacement.dirty = state.dirty
            replacement.clean = state.clean
            replacement.failures = state.failures
            replacement.retryAfter = state.retryAfter
            states[instanceId] = replacement
            return await start(fresh, state: replacement, lease: lease, allowPreparationRecovery: false)
        }
        // Drop only OUR flight. Unregister on the background I/O lock; an old
        // deferred cleanup cannot detach a replacement native gate registration.
        if flights[instanceId]?.id == id { flights[instanceId] = nil }
        if registered { await dependencies.unregister(identity, id) }
        // No failure retry loop. A successful read overlapped by chat consumption
        // gets one debounced followup; QuotaStore tick owns future failed retries.
        if succeeded, foregroundLease == lease, checkIns[instanceId] == nil,
           dependencies.current(identity), let state = states[instanceId],
           state.identity.sameIdentity(as: identity), state.dirty != state.clean {
            schedule(instanceId, delay: debounce)
        }
        return result
    }

    private static func quotaError(_ error: Error, now: Date) -> QuotaError {
        let kind: QuotaError.Kind
        if let failure = error as? TraeCheckInProtocol.Failure {
            switch failure {
            case .authentication: kind = .unauthorized
            case .invalidResponse: kind = .badResponse
            case .server: kind = .server
            case .unsupportedAccount: kind = .missingCredential
            default: kind = .network
            }
        } else if error is WorkBuddyChinaOAuthManager.ManagerError {
            kind = .unauthorized
        } else {
            kind = .network
        }
        return QuotaError(kind: kind, detail: "Native balance refresh failed", httpStatus: nil,
                          at: now, retryAfter: nil)
    }
}

// MARK: - Production identity / credential / transport adapters

extension NativeBalanceRefreshCoordinator.Dependencies {
    @MainActor static var live: Self {
        Self(context: { id in
            ProviderConfigStore.shared.instance(for: id).flatMap { NativeBalanceRequestContext.make(instance: $0) }
        }, stamp: { ProviderCredentialCache.shared.cheapCredentialStamp(for: $0) },
        capture: NativeBalanceLive.capture,
        current: NativeBalanceLive.current,
        prepare: NativeBalanceLive.prepare,
        validatePrepared: NativeBalanceLive.validatePrepared,
        transport: NativeBalanceLive.send,
        parse: NativeBalanceLive.parse,
        begin: { identity in
            guard NativeBalanceLive.current(identity) else { return nil }
            return QuotaStore.shared.beginNativeBalanceObservation(instanceId: identity.instanceId,
                                                                   fence: identity.nativeFence)
        }, observe: { QuotaStore.shared.observeNativeBalance($0, remaining: $1, validBefore: $2) },
        register: NativeBalanceLive.register,
        unregister: NativeBalanceLive.unregister,
        now: Date.init,
        sleep: { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) })
    }
}

@MainActor
private enum NativeBalanceLive {
    /// Billing and chat now share the exact same renewal singleflight and gate.
    private static let workBuddyCredentials = WorkBuddyChinaOAuthManager.shared
    private struct Snapshot: Sendable {
        let workBuddyStamp: WorkBuddyOAuthCredentialGate.Stamp?
        let traeStamp: TraeCheckInCredentialGate.Stamp?
        let values: [String]
        var fingerprint: String {
            let data = (try? JSONEncoder().encode(values)) ?? Data()
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        var traeCredential: TraeCheckInProtocol.Credential {
            .init(token: values[0], deviceID: values[1], site: values[2], gate: values[3], apiOrigin: values[4])
        }
    }
    static func capture(_ context: NativeBalanceRequestContext, _ stamp: UInt64?) -> NativeBalanceConsumption? {
        guard let stamp, context.isCurrent,
              ProviderCredentialCache.shared.cheapCredentialStamp(for: context.instanceId) == stamp else { return nil }
        let fence: NativeBalanceCredentialFence
        switch context.kind {
        case .workBuddy:
            fence = .workBuddy(WorkBuddyOAuthCredentialGate.shared.stamp(instanceId: context.instanceId))
        case .trae(let configuration):
            fence = .trae(TraeCheckInCredentialGate.shared.stamp(context.instanceId), configuration: configuration)
        }
        guard fence.isCurrent(instanceId: context.instanceId) else { return nil }
        return .init(context: context, credentialStamp: stamp, nativeFence: fence)
    }
    static func current(_ identity: NativeBalanceConsumption) -> Bool {
        identity.context.isCurrent
            && ProviderCredentialCache.shared.cheapCredentialStamp(for: identity.instanceId) == identity.credentialStamp
            && identity.nativeFence.isCurrent(instanceId: identity.instanceId)
    }
    /// This is the same native tuple/gate snapshot discipline used by the OAuth
    /// manager and check-in stores, without their UI cache or details-visible lease.
    private static func snapshot(_ identity: NativeBalanceConsumption) async -> Snapshot {
        let id = identity.instanceId
        switch identity.context.kind {
        case .workBuddy:
            return await Task.detached(priority: .userInitiated) {
                let (stamp, values) = WorkBuddyOAuthCredentialGate.shared.snapshot(instanceId: id) {
                    WorkBuddyChinaOAuthManager.credentialAccounts.map {
                        ProviderKeychainHelper.loadOAuthString(instanceId: id, account: $0) ?? ""
                    }
                }
                return Snapshot(workBuddyStamp: stamp, traeStamp: nil, values: values)
            }.value
        case .trae:
            return await Task.detached(priority: .userInitiated) {
                let (stamp, values) = TraeCheckInCredentialGate.shared.snapshot(id) {
                    [TraeKeychain.access, TraeKeychain.deviceID, TraeKeychain.site,
                     TraeKeychain.gate, TraeKeychain.apiOrigin, "manual-oauth-token"].map {
                        ProviderKeychainHelper.loadOAuthString(instanceId: id, account: $0) ?? ""
                    }
                }
                return Snapshot(workBuddyStamp: nil, traeStamp: stamp, values: values)
            }.value
        }
    }
    private static func matches(_ snapshot: Snapshot, _ identity: NativeBalanceConsumption) -> Bool {
        switch identity.nativeFence {
        case .workBuddy(let stamp): return snapshot.workBuddyStamp == stamp
        case .trae(let stamp, _): return snapshot.traeStamp == stamp
        }
    }
    static func prepare(_ identity: NativeBalanceConsumption) async throws -> NativeBalanceRefreshCoordinator.Preparation {
        guard current(identity) else { throw CancellationError() }
        let request: URLRequest
        let saved: Snapshot
        switch identity.context.kind {
        case .workBuddy(let region):
            // Bracket ONE manager acquisition with gate-protected snapshots. A
            // stable-token wrapper alone cannot tell renewal from an unrelated
            // generic notification, and must not authorize recovery.
            let before = await snapshot(identity)
            guard current(identity), matches(before, identity) else { throw CancellationError() }
            let token = try await workBuddyCredentials.validAccessToken(instanceId: identity.instanceId)
            try Task.checkCancellation()
            let stamp = ProviderCredentialCache.shared.cheapCredentialStamp(for: identity.instanceId)
            saved = await snapshot(identity)
            try Task.checkCancellation()
            guard identity.context.isCurrent, identity.nativeFence.isCurrent(instanceId: identity.instanceId),
                  matches(saved, identity),
                  ProviderCredentialCache.shared.cheapCredentialStamp(for: identity.instanceId) == stamp,
                  saved.values.first == token else { throw CancellationError() }
            if stamp != identity.credentialStamp {
                guard NativeBalanceRefreshCoordinator.permitsWorkBuddyRenewal(
                    before: before.values, after: saved.values, token: token,
                    oldStamp: identity.credentialStamp, newStamp: stamp, now: Date(),
                    committedRotation: WorkBuddyChinaOAuthManager.rotationReceipts.contains(identity.instanceId,
                        before: identity.credentialStamp, after: stamp)),
                    let fresh = capture(identity.context, stamp), identity.sameAccount(as: fresh)
                else { throw CancellationError() }
                return .workBuddyRenewed(fresh)
            }
            guard current(identity), !token.isEmpty,
                  token.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }) else { throw CancellationError() }
            let origin = region == .china ? "https://www.codebuddy.cn" : "https://www.workbuddy.ai"
            var value = URLRequest(url: URL(string: origin + "/billing/meter/get-user-resource-summary")!,
                                   cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            value.httpMethod = "POST"
            value.httpBody = Data("{}".utf8)
            value.httpShouldHandleCookies = false
            value.setValue("application/json", forHTTPHeaderField: "Content-Type")
            value.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            value.setValue("1", forHTTPHeaderField: "x-codebuddy-request")
            value.setValue(region.userAgent, forHTTPHeaderField: "User-Agent")
            value.setValue(region.acceptLanguage, forHTTPHeaderField: "Accept-Language")
            request = value
        case .trae:
            saved = await snapshot(identity)
            guard current(identity), matches(saved, identity) else { throw CancellationError() }
            // Imported manual overrides must never be forwarded as native CN OAuth.
            guard saved.values[5].isEmpty, saved.traeCredential.eligible else {
                throw TraeCheckInProtocol.Failure.unsupportedAccount
            }
            request = try TraeCreditProtocol.request(credential: saved.traeCredential)
        }
        try Task.checkCancellation()
        return .ready(.init(request: request, fingerprint: saved.fingerprint))
    }
    static func validatePrepared(_ identity: NativeBalanceConsumption,
                                 _ prepared: NativeBalanceRefreshCoordinator.Prepared) async throws -> Bool {
        try Task.checkCancellation()
        guard current(identity) else { return false }
        let fresh = await snapshot(identity)
        try Task.checkCancellation()
        return current(identity) && matches(fresh, identity) && fresh.fingerprint == prepared.fingerprint
    }

    static func register(_ identity: NativeBalanceConsumption, _ id: UUID,
                         _ task: Task<QuotaRefreshResult, Never>) async -> Bool {
        // Gate registration uses its I/O lock. Never wait for that lock on UI.
        switch identity.nativeFence {
        case .workBuddy(let stamp):
            return await Task.detached {
                WorkBuddyOAuthCredentialGate.shared.register(stamp, id: id, cancel: { task.cancel() })
            }.value
        case .trae(let stamp, _):
            return await Task.detached {
                TraeCheckInCredentialGate.shared.register(stamp, flight: id, cancel: { task.cancel() })
            }.value
        }
    }
    static func unregister(_ identity: NativeBalanceConsumption, _ id: UUID) async {
        switch identity.nativeFence {
        case .workBuddy(let stamp):
            await Task.detached { WorkBuddyOAuthCredentialGate.shared.unregister(stamp, id: id) }.value
        case .trae(let stamp, _):
            await Task.detached { TraeCheckInCredentialGate.shared.unregister(stamp, flight: id) }.value
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: NativeBalanceRedirectBlocker(), delegateQueue: nil)
    }()
    static func send(_ request: URLRequest) async throws -> NativeBalanceRefreshCoordinator.Reply {
        let allowed = [
            "https://www.codebuddy.cn/billing/meter/get-user-resource-summary",
            "https://www.workbuddy.ai/billing/meter/get-user-resource-summary",
            TraeCreditProtocol.url.absoluteString
        ]
        guard request.httpMethod == "POST", !request.httpShouldHandleCookies,
              let url = request.url, allowed.contains(url.absoluteString) else {
            throw TraeCheckInProtocol.Failure.unsupportedAccount
        }
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw TraeCheckInProtocol.Failure.invalidResponse }
        return .init(status: response.statusCode, data: data)
    }

    static func parse(_ context: NativeBalanceRequestContext, _ reply: NativeBalanceRefreshCoordinator.Reply,
                      _ now: Date) throws -> NativeBalanceRefreshCoordinator.Balance {
        switch context.kind {
        case .workBuddy:
            if reply.status == 401 || reply.status == 403 { throw TraeCheckInProtocol.Failure.authentication }
            guard reply.status == 200 else { throw TraeCheckInProtocol.Failure.server }
            // Existing WB parser is strict about JSON booleans/non-finite/negative
            // values. Verify the envelope's integer code before passing body.data.
            guard reply.data.count <= 1_048_576,
                  let root = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any],
                  root["error"] == nil || root["error"] is NSNull,
                  let code = root["code"] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(),
                  code.doubleValue.isFinite, code.doubleValue == 0,
                  let data = root["data"] as? [String: Any],
                  let remaining = WorkBuddyCreditSummary.parse(data).remainingCredits else {
                throw TraeCheckInProtocol.Failure.invalidResponse
            }
            return .init(remaining: remaining)
        case .trae:
            let summary = try TraeCreditSummary.parse(.init(status: reply.status, data: reply.data), now: now)
            // Preserve the existing native snapshot's TRAE-only unlimited sentinel.
            let remaining: Double
            switch summary.traeRemainingBalance {
            case .finite(let value): remaining = value
            case .unlimited: remaining = -1
            case nil: throw TraeCheckInProtocol.Failure.invalidResponse
            }
            return .init(remaining: remaining, validBefore: summary.balanceValidBefore)
        }
    }
}

/// No redirect (even same-host) may replay a native bearer/JWT. Default TLS only.
private final class NativeBalanceRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
