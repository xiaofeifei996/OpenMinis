import Foundation
import Combine
import CryptoKit

/// App integration only. Persistence contains opt-in flags, identity digests and
/// server-confirmed display data; credentials stay in the existing Keychain.
@MainActor
final class WorkBuddyCheckInStore: ObservableObject {
    static let shared = WorkBuddyCheckInStore()
    private var observations = Set<AnyCancellable>()
    private var started = false
    private var restoration: Task<Void, Never>?
    private var restored = false
    private var revision: UInt64 = 0
    private var persisted: [String: WorkBuddyCheckInEngine.Record] = [:]
    private var balanceRefreshLeases: [String: UUID] = [:]
    private var pendingBalanceObservations: [String: (WorkBuddyCheckInEngine.Account, NativeBalanceObservation)] = [:]
    /// `.task` on a lazily-rendered `List` section can be cancelled/recreated as
    /// the section leaves/re-enters the viewport. Keep the status request owned
    /// by the store and throttle automatic page-entry reads; manual refresh
    /// remains an explicit, immediate action.
    private static let pageEntryStatusCooldown: TimeInterval = 5 * 60
    private var pageEntryStatusLastStarted: [String: Date] = [:]
    private var pageEntryStatusTokens: [String: UUID] = [:]
    private var pageEntryStatusTasks: [String: Task<Void, Never>] = [:]
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // Ephemeral still has a memory URLCache. Billing status/remaining must
        // come from the server after a claim, never a cached POST response.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration,
                          delegate: WorkBuddyBillingRedirectBlocker(), delegateQueue: nil)
    }()
    private lazy var accounts = WorkBuddyCheckInAccountCache(descriptor: Self.descriptor, load: { descriptor in
        // The cache keeps only a digest/stamp. Secret bytes never return to UI.
        await Task.detached(priority: .userInitiated) {
            let (stamp, value) = WorkBuddyOAuthCredentialGate.shared.snapshot(instanceId: descriptor.id) {
                let token = ProviderKeychainHelper.loadOAuthString(instanceId: descriptor.id, account: "manual-oauth-token") ?? ""
                let uid = ProviderKeychainHelper.loadOAuthString(instanceId: descriptor.id, account: "workbuddy-user-id") ?? ""
                let domain = ProviderKeychainHelper.loadOAuthString(instanceId: descriptor.id, account: "workbuddy-domain") ?? ""
                let provider = descriptor.region == .china ? ProviderType.workBuddyChina : .workBuddyAI
                let source = provider.rawValue + ":" + domain + ":" + (uid.isEmpty ? token : uid)
                let identity = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
                return (identity, !token.isEmpty)
            }
            return WorkBuddyCheckInAccountCache.Resolution(stamp: stamp, identity: value.0, authenticated: value.1)
        }.value
    })
    private(set) lazy var engine: WorkBuddyCheckInEngine = {
        let engine = WorkBuddyCheckInEngine(account: { [weak self] in self?.currentAccount($0) }) { [weak self] acc, path in
            guard let self else { throw CancellationError() }
            return try await self.request(acc, path: path)
        }
        engine.changed = { [weak self] in self?.publish() }
        engine.balanceRefreshStarted = { [weak self] account in
            guard let self, self.currentAccount(account.id) == account else { return }
            self.pendingBalanceObservations[account.id] = nil
            QuotaStore.shared.invalidateNativeBalance(instanceId: account.id)
        }
        engine.balanceObserved = { [weak self] account, remaining in
            guard let self, let pending = self.pendingBalanceObservations[account.id], pending.0 == account else { return }
            self.pendingBalanceObservations[account.id] = nil
            QuotaStore.shared.observeNativeBalance(pending.1, remaining: remaining)
        }
        return engine
    }()

    private func publish() {
        // Engine.changed fires immediately after an accepted flight is installed
        // and again after that exact flight is removed/cancelled. Tie ownership
        // to engine busy state, NOT a coalesced observer's await/cancellation.
        for id in Set(engine.records.keys).union(balanceRefreshLeases.keys) {
            if engine.busy(id) {
                if balanceRefreshLeases[id] == nil {
                    balanceRefreshLeases[id] = NativeBalanceRefreshCoordinator.shared.beginCheckIn(instanceId: id)
                }
            } else if let lease = balanceRefreshLeases.removeValue(forKey: id) {
                NativeBalanceRefreshCoordinator.shared.endCheckIn(instanceId: id, lease: lease)
            }
        }
        objectWillChange.send()
        // Busy/observer notifications do not encode/write unchanged records.
        guard restored, engine.records != persisted else { return }
        persisted = engine.records
        revision += 1
        let records = persisted, version = revision
        Task { await WorkBuddyCheckInPersistence.shared.save(records, revision: version) }
    }

    private init() {}

    static func supports(_ instance: ProviderInstance) -> Bool {
        (instance.providerType == .workBuddyChina || instance.providerType == .workBuddyAI)
            && instance.credentialType == .oauth
    }

    /// Synchronous UI/engine access reads only the credential-free snapshot.
    func authenticated(_ id: String) -> Bool { accounts.account(id)?.authenticated == true }
    func resolved(_ id: String) -> Bool { accounts.account(id) != nil }

    /// No Keychain access: extend the native snapshot with the synchronous
    /// generic config epoch so A→B→A cannot revive a pre-summary flight.
    private func currentAccount(_ id: String) -> WorkBuddyCheckInEngine.Account? {
        guard var account = accounts.account(id) else { return nil }
        account.configurationVersion = NativeBalanceConfigurationGate.generation(id)
        return account
    }

    private static func descriptor(_ id: String) -> WorkBuddyCheckInAccountCache.Descriptor? {
        guard let instance = ProviderConfigStore.shared.instance(for: id), supports(instance) else { return nil }
        return .init(id: id, region: instance.providerType == .workBuddyAI ? .international : .china,
                     enabled: instance.isEnabled)
    }

    /// Call from tasks/actions, never body. Restore flags before reconciliation
    /// and resolve identity before the engine can observe a restored record.
    private func prepare(_ id: String) async {
        start()
        await restoration?.value
        await accounts.resolve(id)
        objectWillChange.send()
    }

    /// Automatic status read when the provider detail page enters view. The
    /// page task is anchored outside the lazy List, so scrolling its sections
    /// cannot recreate this read. Keep it store-owned and throttle repeat page
    /// entries; the refresh icon still calls `run(..., .status)` directly.
    func refreshStatusOnPageEntry(_ id: String) {
        guard pageEntryStatusTasks[id] == nil else { return }
        let now = Date()
        if let last = pageEntryStatusLastStarted[id],
           now.timeIntervalSince(last) < Self.pageEntryStatusCooldown { return }
        pageEntryStatusLastStarted[id] = now
        let token = UUID()
        pageEntryStatusTokens[id] = token
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(id, intent: .status)
            // A credential replacement may have revoked this task and started
            // a newer one; an older completion cannot erase the newer handle.
            guard self.pageEntryStatusTokens[id] == token else { return }
            self.pageEntryStatusTasks[id] = nil
            self.pageEntryStatusTokens[id] = nil
        }
        pageEntryStatusTasks[id] = task
    }

    func run(_ id: String, intent: WorkBuddyCheckInEngine.Intent) async {
        if intent == .status || intent == .manual || intent == .automatic {
            pageEntryStatusLastStarted[id] = Date()
        }
        await prepare(id)
        guard !Task.isCancelled else { return }
        await engine.run(id, intent: intent)
        // Only the engine's newly accepted flight revokes the previous balance.
        // A resumed/coalesced waiter must never clear a newer flight's result.
    }

    func start() {
        guard !started else { return }
        started = true
        restoration = Task {
            let saved = await WorkBuddyCheckInPersistence.shared.load()
            engine.restore(saved)
            persisted = saved
            restored = true
            publish()
        }
        ProviderConfigStore.shared.$authRevision.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                await Task.yield()
                await self?.reconcile()
            }
        }.store(in: &observations)
        ProviderConfigStore.shared.$config.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                await Task.yield()
                await self?.reconcile()
            }
        }.store(in: &observations)
        Task { await reconcile() }
    }

    private func reconcile() async {
        await restoration?.value
        let ids = ProviderConfigStore.shared.instances.filter(Self.supports).map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await self.accounts.resolve(id) } }
        }
        // Re-read after suspension: deletion/retyping while loading wins.
        let current = ProviderConfigStore.shared.instances.filter(Self.supports).map(\.id)
        for id in Set(ids).subtracting(current) {
            accounts.discard(id)
            pageEntryStatusTokens[id] = nil
            pageEntryStatusTasks.removeValue(forKey: id)?.cancel()
            pageEntryStatusLastStarted[id] = nil
        }
        engine.reconcile(current)
        objectWillChange.send()
    }

    /// Called only for explicit credential replacement/deletion, not an OAuth
    /// refresh. It also cancels an in-flight POST's result publication.
    func credentialsReplaced(instanceId: String) {
        // Shared Keychain helpers are used by every provider. Do not create or
        // mutate check-in state for unrelated providers. Removed instances are
        // purged by the config reconciliation observer.
        guard let instance = ProviderConfigStore.shared.instance(for: instanceId), Self.supports(instance) else { return }
        accounts.discard(instanceId)
        pageEntryStatusTokens[instanceId] = nil
        pageEntryStatusTasks.removeValue(forKey: instanceId)?.cancel()
        pageEntryStatusLastStarted[instanceId] = nil
        pendingBalanceObservations[instanceId] = nil
        QuotaStore.shared.invalidateNativeBalance(instanceId: instanceId)
        objectWillChange.send()
        engine.reset(instanceId)
        Task { await reconcile() }
    }

    func onActive() async {
        start()
        await restoration?.value
        objectWillChange.send()
        // Resolve and schedule independently per account; a slow resolver must
        // not hold up another account's automatic run.
        let ids = ProviderConfigStore.shared.instances.filter {
            Self.supports($0) && $0.providerType == .workBuddyChina && $0.isEnabled
        }.map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask {
                    await self.accounts.resolve(id)
                    await self.runAutomaticIfEnabled(id)
                }
            }
        }
    }

    private func runAutomaticIfEnabled(_ id: String) async {
        guard engine.record(id)?.automatic == true else { return }
        // The foreground task already includes a status + remaining-credits
        // read; do not immediately duplicate it when the detail section appears.
        pageEntryStatusLastStarted[id] = Date()
        await engine.run(id, intent: .automatic)
    }

    private func request(_ acc: WorkBuddyCheckInEngine.Account, path: String) async throws -> WorkBuddyCheckInEngine.Reply {
        try Task.checkCancellation()
        guard currentAccount(acc.id) == acc else { throw CancellationError() }
        let token: String
        do {
            token = try await WorkBuddyChinaOAuthManager.shared.validAccessToken(instanceId: acc.id)
        } catch {
            throw try WorkBuddyCheckInOAuthError.failure(error)
        }
        try Task.checkCancellation()
        let balanceCredentialStamp = ProviderCredentialCache.shared.cheapCredentialStamp(for: acc.id)
        // Fresh background identity check also catches external Keychain sync
        // that did not pass through the process-local revocation gate. Do not
        // use the UI TTL or join a snapshot older than token retrieval here.
        await accounts.resolve(acc.id, force: true)
        try Task.checkCancellation()
        // Refresh can suspend; recheck disable/logout/account changes BEFORE
        // transmitting a billing mutation with the refreshed token.
        guard currentAccount(acc.id) == acc else { throw CancellationError() }
        let host = acc.region == .china ? "https://www.codebuddy.cn" : "https://www.workbuddy.ai"
        guard let url = URL(string: host + path) else { throw WorkBuddyCheckInEngine.Failure.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "x-codebuddy-request")
        request.setValue(acc.region.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(acc.region.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        request.httpShouldHandleCookies = false
        let balanceObservation: NativeBalanceObservation?
        if path == "/billing/meter/get-user-resource-summary" {
            let stamp = WorkBuddyOAuthCredentialGate.shared.stamp(instanceId: acc.id)
            guard stamp.generation == acc.credentialVersion,
                  WorkBuddyOAuthCredentialGate.shared.isCurrent(stamp) else { throw CancellationError() }
            // Token rotation and forced native identity validation are complete.
            // Capture the generic epoch HERE, never relabel it after awaiting.
            balanceObservation = ProviderCredentialCache.shared.cheapCredentialStamp(for: acc.id) == balanceCredentialStamp
                ? QuotaStore.shared.beginNativeBalanceObservation(instanceId: acc.id, fence: .workBuddy(stamp)) : nil
        } else { balanceObservation = nil }
        pendingBalanceObservations[acc.id] = balanceObservation.map { (acc, $0) }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        if balanceObservation != nil {
            await accounts.resolve(acc.id, force: true)
            try Task.checkCancellation()
            guard currentAccount(acc.id) == acc else { throw CancellationError() }
        }
        guard let http = response as? HTTPURLResponse else { throw WorkBuddyCheckInEngine.Failure.invalidResponse }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let reply = WorkBuddyCheckInEngine.Reply(status: http.statusCode, data: data,
                     serverDate: http.value(forHTTPHeaderField: "Date").flatMap(formatter.date(from:)))
        return reply
    }
}

/// Never forward the bearer header to a redirected billing endpoint. TLS uses
/// URLSession's default trust evaluation (no challenge override).
private final class WorkBuddyBillingRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
