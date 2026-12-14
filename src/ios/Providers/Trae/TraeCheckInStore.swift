import Foundation
import Combine
import CryptoKit
import UIKit

/// Native integration. UI reads credential-free snapshots only. No secrets,
/// status observations or inferred check-in dates are persisted. Only per-instance
/// opt-in booleans are stored; all credential loading remains off MainActor.
@MainActor
final class TraeCheckInStore: ObservableObject {
    static let shared = TraeCheckInStore()
    private typealias Gate = TraeCheckInCredentialGate
    private typealias Wire = TraeCheckInProtocol
    private struct Resolution {
        let stamp: Gate.Stamp
        let configuration: UUID
        let account: TraeCheckInEngine.Account?
    }
    private struct Snapshot: Sendable {
        let stamp: Gate.Stamp
        let identity: String
        let credential: Wire.Credential
        let hasManualOverride: Bool
        var eligible: Bool { credential.eligible && !hasManualOverride }
    }
    private var resolutions: [String: Resolution] = [:]
    private var preparations: [String: UUID] = [:]
    private var visible: [String: UUID] = [:]
    private var balanceRefreshLeases: [String: UUID] = [:]
    private var pendingBalanceObservations: [String: (TraeCheckInEngine.Account, NativeBalanceObservation)] = [:]
    private var restoration: Task<Void, Never>?
    private var preferenceRevision: UInt64 = 0
    private var observations = Set<AnyCancellable>()
    private var started = false
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: TraeCheckInRedirectBlocker(), delegateQueue: nil)
    }()
    private(set) lazy var engine = TraeCheckInEngine(account: { [weak self] id in
        self?.currentAccount(id)
    }, transport: { [weak self] account, endpoint in
        guard let self else { throw CancellationError() }
        return try await self.request(account, .checkIn(endpoint))
    })
    private(set) lazy var creditEngine = TraeCreditRefreshEngine(account: { [weak self] id in
        self?.currentAccount(id)
    }, transport: { [weak self] account in
        guard let self else { throw CancellationError() }
        return try await self.request(account, .credits)
    })
    private enum Request { case checkIn(Wire.Endpoint), credits }
    private init() { }

    static func supports(_ instance: ProviderInstance) -> Bool {
        instance.providerType == .trae || instance.providerType == .traeInternational
    }
    private func configuration(_ id: String) -> UUID? {
        guard UIApplication.shared.applicationState == .active,
              let instance = ProviderConfigStore.shared.instance(for: id) else { return nil }
        // Synchronously rotated by config.didSet for this instance, including
        // sync/reload and ABA transitions. Unrelated edits keep this epoch.
        return TraeCheckInConfigurationGate.shared.generation(for: instance.traeCheckInConfiguration)
    }
    private func currentAccount(_ id: String) -> TraeCheckInEngine.Account? {
        guard visible[id] != nil, let item = resolutions[id], Gate.shared.isCurrent(item.stamp),
              configuration(id) == item.configuration else { return nil }
        return item.account
    }
    /// Credential-free UI task key; sync/reload do not bump configRevision.
    func configurationGeneration(_ id: String) -> UUID? { configuration(id) }
    func available(_ id: String) -> Bool { currentAccount(id) != nil }
    func loading(_ id: String) -> Bool {
        guard let config = configuration(id) else { return false }
        guard let item = resolutions[id], item.configuration == config,
              Gate.shared.isCurrent(item.stamp) else { return true }
        return false
    }
    func start() {
        guard !started else { return }
        started = true
        restoration = Task {
            let flags = await TraeCheckInPreferences.shared.load()
            // In-memory changes win if opt-out races preference restoration;
            // preserve saved flags for every untouched instance.
            engine.restoreAutomatic(flags.merging(engine.automatic) { _, current in current })
            objectWillChange.send()
        }
        engine.changed = { [weak self] in self?.objectWillChange.send() }
        creditEngine.changed = { [weak self] in self?.objectWillChange.send() }
        creditEngine.balanceObserved = { [weak self] account, summary in
            guard let self, let pending = self.pendingBalanceObservations[account.id], pending.0 == account else { return }
            self.pendingBalanceObservations[account.id] = nil
            let remaining: Double?
            switch summary.traeRemainingBalance {
            case .finite(let value): remaining = value
            case .unlimited: remaining = -1
            case nil: remaining = nil
            }
            QuotaStore.shared.observeNativeBalance(pending.1, remaining: remaining,
                                                    validBefore: summary.balanceValidBefore)
        }
        ProviderConfigStore.shared.$config.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                await Task.yield()
                self?.reconcile()
            }
        }.store(in: &observations)
        ProviderConfigStore.shared.$authRevision.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.reconcile() }
        }.store(in: &observations)
    }
    private func reconcile() {
        let ids = Set(ProviderConfigStore.shared.instances.filter(Self.supports).map(\.id))
        for id in Array(resolutions.keys) {
            if !ids.contains(id) || configuration(id) != resolutions[id]?.configuration
                || !Gate.shared.isCurrent(resolutions[id]!.stamp) { clear(id) }
        }
        engine.reconcile(ids)
        objectWillChange.send()
    }
    /// Called synchronously via the credential gate and then on MainActor by
    /// shared Keychain helpers. Rotation conservatively revokes observations too.
    func credentialsReplaced(instanceId: String) {
        QuotaStore.shared.invalidateNativeBalance(instanceId: instanceId)
        clear(instanceId)
    }
    func clear(_ id: String) {
        // Detail cancellation intentionally leaves an accepted passive balance
        // in QuotaStore. Its independent native/config/generic gates still apply.
        visible[id] = nil
        preparations[id] = nil
        pendingBalanceObservations[id] = nil
        resolutions[id] = nil
        engine.reset(id)
        creditEngine.reset(id)
        releaseBalanceLease(id)
        objectWillChange.send()
    }
    private func releaseBalanceLease(_ id: String) {
        guard let lease = balanceRefreshLeases.removeValue(forKey: id) else { return }
        NativeBalanceRefreshCoordinator.shared.endCheckIn(instanceId: id, lease: lease)
    }
    /// Called when leaving foreground. Returning never restores an old "signed"
    /// flag based on local date. Only a fresh status query can establish it.
    func suspend() {
        visible.removeAll()
        preparations.removeAll()
        pendingBalanceObservations.removeAll()
        resolutions.removeAll()
        engine.resetAll()
        creditEngine.resetAll()
        for id in Array(balanceRefreshLeases.keys) { releaseBalanceLease(id) }
        objectWillChange.send()
    }
    /// Detail-only scheduling: no application-wide hook or timer is installed.
    func enterForeground(_ id: String) async {
        start()
        guard configuration(id) != nil, visible[id] == nil else { return }
        visible[id] = UUID()
        await run(id, intent: .automatic)
    }
    func setAutomatic(_ enabled: Bool, id: String) {
        guard !enabled || available(id) else { return }
        // Rotate the visibility lease too: this revokes runs still awaiting
        // preference restoration, before they have a preparation/engine flight.
        if visible[id] != nil { visible[id] = UUID() }
        let lease = visible[id]
        preparations[id] = nil
        pendingBalanceObservations[id] = nil
        QuotaStore.shared.invalidateNativeBalance(instanceId: id)
        creditEngine.reset(id)
        engine.setAutomatic(enabled, id: id)
        releaseBalanceLease(id)
        preferenceRevision += 1
        let revision = preferenceRevision
        Task {
            await self.restoration?.value
            guard self.preferenceRevision == revision else { return }
            await TraeCheckInPreferences.shared.save(self.engine.automatic, revision: revision)
        }
        if enabled {
            Task {
                guard let lease, self.visible[id] == lease,
                      self.engine.automatic[id] == true else { return }
                await self.run(id, intent: .automatic)
            }
        }
    }
    func run(_ id: String, intent: TraeCheckInEngine.Intent) async {
        start()
        guard let lease = visible[id] else { return }
        await restoration?.value
        guard !Task.isCancelled, visible[id] == lease else { return }
        guard let config = configuration(id) else { clear(id); return }
        guard preparations[id] == nil, !engine.busy(id), !creditEngine.busy(id) else { return }
        let preparation = UUID()
        preparations[id] = preparation
        defer { if preparations[id] == preparation { preparations[id] = nil } }
        let snapshot = await Self.load(id)
        guard !Task.isCancelled, visible[id] == lease, preparations[id] == preparation, configuration(id) == config,
              Gate.shared.isCurrent(snapshot.stamp) else { return }
        let account: TraeCheckInEngine.Account? = snapshot.eligible
            ? .init(id: id, identity: snapshot.identity,
                    generation: snapshot.stamp.generation, configuration: config) : nil
        resolutions[id] = Resolution(stamp: snapshot.stamp, configuration: config, account: account)
        objectWillChange.send()
        guard let account else {
            QuotaStore.shared.invalidateNativeBalance(instanceId: id)
            engine.reset(id); creditEngine.reset(id); return
        }
        let balanceLease = NativeBalanceRefreshCoordinator.shared.beginCheckIn(instanceId: id)
        balanceRefreshLeases[id] = balanceLease
        defer {
            if balanceRefreshLeases[id] == balanceLease { releaseBalanceLease(id) }
        }
        // This preparation owns the refresh. Revoke both presentation paths
        // BEFORE status/claim suspends; cancellation or a failed confirmation
        // must not leave the pre-check-in amount visible in the composer.
        // Busy/late callers return above and cannot clear another run's result.
        pendingBalanceObservations[id] = nil
        QuotaStore.shared.invalidateNativeBalance(instanceId: id)
        creditEngine.reset(id)
        if intent == .automatic { await engine.enterForeground(id) }
        else { await engine.run(id, intent: intent) }
        // No entitlement request exists in TraeAPI/AccountManager/quota. Reuse
        // this preparation and the fenced transport, querying exactly once
        // AFTER the status/claim/confirmation chain (also after status errors).
        guard !Task.isCancelled, visible[id] == lease, preparations[id] == preparation,
              currentAccount(id) == account else { return }
        QuotaStore.shared.invalidateNativeBalance(instanceId: id)
        await creditEngine.refresh(id)
    }
    private nonisolated static func load(_ id: String) async -> Snapshot {
        await Task.detached(priority: .userInitiated) {
            let (stamp, values) = Gate.shared.snapshot(id) {
                [TraeKeychain.access, TraeKeychain.deviceID, TraeKeychain.site,
                 TraeKeychain.gate, TraeKeychain.apiOrigin, "manual-oauth-token"].map {
                    ProviderKeychainHelper.loadOAuthString(instanceId: id, account: $0) ?? ""
                }
            }
            // Length-delimited JSON avoids concatenation ambiguities. Hash is
            // process-memory-only, never logged or stored in defaults/files.
            let bytes = (try? JSONEncoder().encode(values)) ?? Data()
            let identity = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return Snapshot(stamp: stamp, identity: identity,
                            credential: Wire.Credential(token: values[0], deviceID: values[1],
                                                        site: values[2], gate: values[3], apiOrigin: values[4]),
                            hasManualOverride: !values[5].isEmpty)
        }.value
    }
    private func request(_ account: TraeCheckInEngine.Account, _ endpoint: Request) async throws -> Wire.Reply {
        try Task.checkCancellation()
        let balanceCredentialStamp = ProviderCredentialCache.shared.cheapCredentialStamp(for: account.id)
        let snapshot = await Self.load(account.id)
        try Task.checkCancellation()
        guard currentAccount(account.id) == account, snapshot.eligible,
              snapshot.identity == account.identity,
              snapshot.stamp.generation == account.generation,
              Gate.shared.isCurrent(snapshot.stamp) else { throw CancellationError() }
        let request: URLRequest
        switch endpoint {
        case .checkIn(let value): request = try Wire.request(value, credential: snapshot.credential)
        case .credits: request = try TraeCreditProtocol.request(credential: snapshot.credential)
        }
        let balanceObservation: NativeBalanceObservation?
        switch endpoint {
        case .checkIn: balanceObservation = nil
        case .credits:
            // Self.load and the native account/gate checks above have finished;
            // this ticket keeps the exact generic epoch at the send boundary.
            balanceObservation = ProviderCredentialCache.shared.cheapCredentialStamp(for: account.id) == balanceCredentialStamp
                ? QuotaStore.shared.beginNativeBalanceObservation(instanceId: account.id,
                    fence: .trae(snapshot.stamp, configuration: account.configuration)) : nil
        }
        switch endpoint {
        case .checkIn: break
        case .credits:
            pendingBalanceObservations[account.id] = balanceObservation.map { (account, $0) }
        }
        let flight = UUID()
        let task = Task {
            try Task.checkCancellation()
            guard self.currentAccount(account.id) == account,
                  Gate.shared.isCurrent(snapshot.stamp) else { throw CancellationError() }
            return try await self.session.data(for: request)
        }
        // MainActor task cannot send until this synchronous registration has
        // completed. A concurrent importer either revokes it or blocks the start.
        guard Gate.shared.register(snapshot.stamp, flight: flight, cancel: { task.cancel() }) else {
            throw CancellationError()
        }
        defer { Gate.shared.unregister(snapshot.stamp, flight: flight) }
        let (data, response) = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        let fresh = await Self.load(account.id)
        try Task.checkCancellation()
        guard currentAccount(account.id) == account, fresh.eligible,
              fresh.identity == account.identity, fresh.stamp == snapshot.stamp,
              Gate.shared.isCurrent(fresh.stamp) else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw Wire.Failure.invalidResponse }
        let reply = Wire.Reply(status: http.statusCode, data: data)
        return reply
    }
}

/// Default URLSession TLS trust; no challenge override. Never follow redirects
/// (including same-host redirects), never replay the Cloud-IDE-JWT elsewhere.
private final class TraeCheckInRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The only durable TRAE check-in data: instance IDs -> opt-in booleans.
/// Revision fencing prevents a delayed opt-in save from overwriting opt-out.
private actor TraeCheckInPreferences {
    static let shared = TraeCheckInPreferences()
    private let key = "trae.checkin.automatic.v1"
    private var revision: UInt64 = 0
    func load() -> [String: Bool] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: Bool] ?? [:]
    }
    func save(_ flags: [String: Bool], revision: UInt64) {
        guard revision > self.revision else { return }
        self.revision = revision
        UserDefaults.standard.set(flags, forKey: key)
    }
}
