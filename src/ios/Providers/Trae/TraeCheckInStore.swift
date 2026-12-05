import Foundation
import Combine
import CryptoKit
import UIKit

/// Native integration. UI reads credential-free snapshots only. No secrets,
/// status observations, opt-ins, or inferred check-in dates are persisted.
@MainActor
final class TraeCheckInStore: ObservableObject {
    static let shared = TraeCheckInStore()
    private typealias Gate = TraeCheckInCredentialGate
    private typealias Wire = TraeCheckInProtocol
    private struct Resolution {
        let stamp: Gate.Stamp
        let configuration: String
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
        return try await self.request(account, endpoint)
    })
    private init() { }

    static func supports(_ instance: ProviderInstance) -> Bool {
        instance.providerType == .trae || instance.providerType == .traeInternational
    }
    private func configuration(_ id: String) -> String? {
        let store = ProviderConfigStore.shared
        guard UIApplication.shared.applicationState == .active,
              let instance = store.instance(for: id), instance.providerType == .trae,
              instance.credentialType == .oauth, instance.isEnabled,
              instance.effectiveCustomBaseURL == nil else { return nil }
        // Monotonic revision also rejects disable/re-enable and retype/restore
        // cycles that happen before a suspended request gets its next actor turn.
        return "trae:oauth:standard:" + String(store.configRevision)
    }
    private func currentAccount(_ id: String) -> TraeCheckInEngine.Account? {
        guard let item = resolutions[id], Gate.shared.isCurrent(item.stamp),
              configuration(id) == item.configuration else { return nil }
        return item.account
    }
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
        engine.changed = { [weak self] in self?.objectWillChange.send() }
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
    func credentialsReplaced(instanceId: String) { clear(instanceId) }
    func clear(_ id: String) {
        preparations[id] = nil
        resolutions[id] = nil
        engine.reset(id)
        objectWillChange.send()
    }
    /// Called when leaving foreground. Returning never restores an old "signed"
    /// flag based on local date. Only a fresh status query can establish it.
    func suspend() {
        preparations.removeAll()
        resolutions.removeAll()
        engine.resetAll()
        objectWillChange.send()
    }
    func run(_ id: String, intent: TraeCheckInEngine.Intent) async {
        start()
        guard let config = configuration(id) else { clear(id); return }
        guard preparations[id] == nil, !engine.busy(id) else { return }
        let preparation = UUID()
        preparations[id] = preparation
        defer { if preparations[id] == preparation { preparations[id] = nil } }
        let snapshot = await Self.load(id)
        guard !Task.isCancelled, preparations[id] == preparation, configuration(id) == config,
              Gate.shared.isCurrent(snapshot.stamp) else { return }
        let account: TraeCheckInEngine.Account? = snapshot.eligible
            ? .init(id: id, identity: snapshot.identity,
                    generation: snapshot.stamp.generation, configuration: config) : nil
        resolutions[id] = Resolution(stamp: snapshot.stamp, configuration: config, account: account)
        objectWillChange.send()
        guard account != nil else { engine.reset(id); return }
        await engine.run(id, intent: intent)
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
    private func request(_ account: TraeCheckInEngine.Account, _ endpoint: Wire.Endpoint) async throws -> Wire.Reply {
        try Task.checkCancellation()
        let snapshot = await Self.load(account.id)
        try Task.checkCancellation()
        guard currentAccount(account.id) == account, snapshot.eligible,
              snapshot.identity == account.identity,
              snapshot.stamp.generation == account.generation,
              Gate.shared.isCurrent(snapshot.stamp) else { throw CancellationError() }
        let request = try Wire.request(endpoint, credential: snapshot.credential)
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
        return Wire.Reply(status: http.statusCode, data: data)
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
