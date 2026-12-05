import Foundation
import Combine
import CryptoKit

/// App integration only. Persistence contains opt-in flags, identity digests and
/// server-confirmed display data; credentials stay in the existing Keychain.
@MainActor
final class WorkBuddyCheckInStore: ObservableObject {
    static let shared = WorkBuddyCheckInStore()
    private static let cacheKey = "workbuddy.checkin.v1"
    private var observations = Set<AnyCancellable>()
    private var started = false
    private let session = URLSession(configuration: .ephemeral,
                                     delegate: WorkBuddyBillingRedirectBlocker(), delegateQueue: nil)
    private(set) lazy var engine: WorkBuddyCheckInEngine = {
        let saved = UserDefaults.standard.data(forKey: Self.cacheKey)
            .flatMap { try? JSONDecoder().decode([String: WorkBuddyCheckInEngine.Record].self, from: $0) } ?? [:]
        let engine = WorkBuddyCheckInEngine(records: saved, account: Self.account) { [weak self] acc, path in
            guard let self else { throw CancellationError() }
            return try await self.request(acc, path: path)
        }
        engine.changed = { [weak self, weak engine] in
            guard let self, let engine else { return }
            self.objectWillChange.send()
            if let data = try? JSONEncoder().encode(engine.records) {
                UserDefaults.standard.set(data, forKey: Self.cacheKey)
            }
        }
        return engine
    }()

    private init() {}

    static func supports(_ instance: ProviderInstance) -> Bool {
        (instance.providerType == .workBuddyChina || instance.providerType == .workBuddyAI)
            && instance.credentialType == .oauth
    }

    func authenticated(_ id: String) -> Bool { Self.account(id)?.authenticated == true }

    private static func account(_ id: String) -> WorkBuddyCheckInEngine.Account? {
        guard let instance = ProviderConfigStore.shared.instance(for: id), supports(instance) else { return nil }
        let token = ProviderKeychainHelper.loadOAuthString(instanceId: id, account: "manual-oauth-token") ?? ""
        let uid = ProviderKeychainHelper.loadOAuthString(instanceId: id, account: "workbuddy-user-id") ?? ""
        let domain = ProviderKeychainHelper.loadOAuthString(instanceId: id, account: "workbuddy-domain") ?? ""
        // Manual-token-only imports have no user ID. Their digest changes when
        // the token changes, conservatively clearing opt-in instead of ever
        // inheriting a different account's successful day.
        let identity = SHA256.hash(data: Data((instance.providerType.rawValue + ":" + domain + ":" +
            (uid.isEmpty ? token : uid)).utf8)).map { String(format: "%02x", $0) }.joined()
        return .init(id: id, region: instance.providerType == .workBuddyAI ? .international : .china,
                     identity: identity, enabled: instance.isEnabled, authenticated: !token.isEmpty)
    }

    func start() {
        guard !started else { return }
        started = true
        ProviderConfigStore.shared.$authRevision.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                await Task.yield()
                self?.reconcile()
            }
        }.store(in: &observations)
        ProviderConfigStore.shared.$config.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                await Task.yield()
                self?.reconcile()
            }
        }.store(in: &observations)
        reconcile()
    }

    private func reconcile() {
        engine.reconcile(ProviderConfigStore.shared.instances.filter(Self.supports).map(\.id))
    }

    /// Called only for explicit credential replacement/deletion, not an OAuth
    /// refresh. It also cancels an in-flight POST's result publication.
    func credentialsReplaced(instanceId: String) {
        // Shared Keychain helpers are used by every provider. Do not create or
        // mutate check-in state for unrelated providers. Removed instances are
        // purged by the config reconciliation observer.
        guard let instance = ProviderConfigStore.shared.instance(for: instanceId), Self.supports(instance) else { return }
        engine.reset(instanceId)
    }

    func onActive() async {
        start()
        reconcile()
        objectWillChange.send()
        // All instances, NOT the active chat's provider. Separate children mean
        // a slow account cannot starve another; no timer/loop/network polling.
        let ids = ProviderConfigStore.shared.instances.filter {
            Self.supports($0) && $0.providerType == .workBuddyChina && $0.isEnabled
                && engine.record($0.id)?.automatic == true
        }.map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await self.engine.run(id, intent: .automatic) } }
        }
    }

    private func request(_ acc: WorkBuddyCheckInEngine.Account, path: String) async throws -> WorkBuddyCheckInEngine.Reply {
        try Task.checkCancellation()
        guard Self.account(acc.id) == acc else { throw CancellationError() }
        let token: String
        do {
            token = try await WorkBuddyChinaOAuthManager.shared.validAccessToken(instanceId: acc.id)
        } catch is CancellationError { throw CancellationError() }
        catch { throw WorkBuddyCheckInEngine.Failure.authentication }
        try Task.checkCancellation()
        // Refresh can suspend; recheck disable/logout/account changes BEFORE
        // transmitting a billing mutation with the refreshed token.
        guard Self.account(acc.id) == acc else { throw CancellationError() }
        let host = acc.region == .china ? "https://www.codebuddy.cn" : "https://www.workbuddy.ai"
        guard let url = URL(string: host + path) else { throw WorkBuddyCheckInEngine.Failure.invalidResponse }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "x-codebuddy-request")
        request.setValue(acc.region.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(acc.region.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        request.httpShouldHandleCookies = false
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw WorkBuddyCheckInEngine.Failure.invalidResponse }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return .init(status: http.statusCode, data: data,
                     serverDate: http.value(forHTTPHeaderField: "Date").flatMap(formatter.date(from:)))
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
