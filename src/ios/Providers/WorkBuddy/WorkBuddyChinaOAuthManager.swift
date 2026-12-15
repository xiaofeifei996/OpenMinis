import Foundation

/// Credential-free evidence around the shared manager's normal rotation sink.
/// Stamps describe generic cache epochs only; callers must still compare the
/// complete native tuple under its gate before accepting a renewal.
final class WorkBuddyOAuthRotationReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [String: (before: UInt64, after: UInt64)] = [:]

    func record(_ instanceId: String, before: UInt64, after: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        latest[instanceId] = (before: before, after: after)
    }

    func contains(_ instanceId: String, before: UInt64, after: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let receipt = latest[instanceId] else { return false }
        return receipt.before == before && receipt.after == after
    }
}
/// Keeps WorkBuddy OAuth credentials usable for chat and billing. The actor
/// owns singleflight bookkeeping; the synchronous gate owns credential lifetime.
@MainActor
final class WorkBuddyChinaOAuthManager {
    static let shared = WorkBuddyChinaOAuthManager()
    nonisolated static let credentialAccounts = [
        "manual-oauth-token", "workbuddy-access-expiry", "workbuddy-refresh-token",
        "workbuddy-refresh-expiry", "workbuddy-domain", "workbuddy-enterprise-id", "workbuddy-user-id"
    ]
    /// Last normal shared-manager raw-write boundary, with no credential data.
    nonisolated static let rotationReceipts = WorkBuddyOAuthRotationReceipts()

    private struct Flight {
        let id: UUID
        let stamp: WorkBuddyOAuthCredentialGate.Stamp
        let task: Task<String, Error>
    }
    private var refreshTasks: [String: Flight] = [:]
    private let gate: WorkBuddyOAuthCredentialGate
    private let read: @Sendable (String) -> [String: String]
    /// Raw writes only. Invoked inside gate.commit; must not reenter the gate.
    private let persist: @Sendable (String, [String: String], Bool) -> Void
    private let region: @MainActor (String) -> WorkBuddyRegion?
    private let refresh: @MainActor (String, String?, String?, WorkBuddyRegion) async throws -> WorkBuddyChinaOAuthFlow.Token
    private let now: @MainActor () -> Date

    // Injection compiles this exact manager in offline fixtures, without a
    // Keychain, configuration singleton, URLSession or live account.
    init(gate: WorkBuddyOAuthCredentialGate = .shared,
         read: @escaping @Sendable (String) -> [String: String] = { id in
             var values: [String: String] = [:]
             for account in WorkBuddyChinaOAuthManager.credentialAccounts {
                 values[account] = ProviderKeychainHelper.loadOAuthString(instanceId: id, account: account)
             }
             return values
         },
         persist: @escaping @Sendable (String, [String: String], Bool) -> Void = { id, values, preserve in
             let cache = ProviderCredentialCache.shared
             let before = cache.cheapCredentialStamp(for: id)
             ProviderKeychainHelper.writeWorkBuddyOAuthRotation(values, instanceId: id,
                                                               preservesWorkBuddyCheckIn: preserve)
             let after = cache.cheapCredentialStamp(for: id)
             WorkBuddyChinaOAuthManager.rotationReceipts.record(id, before: before, after: after)
         },
         region: @escaping @MainActor (String) -> WorkBuddyRegion? = { id in
             guard let instance = ProviderConfigStore.shared.instance(for: id),
                   instance.isEnabled, instance.credentialType == .oauth else { return nil }
             switch instance.providerType {
             case .workBuddyChina: return .china
             case .workBuddyAI: return .international
             default: return nil
             }
         },
         refresh: @escaping @MainActor (String, String?, String?, WorkBuddyRegion) async throws -> WorkBuddyChinaOAuthFlow.Token = {
             try await WorkBuddyChinaOAuthFlow.refreshToken($0, domain: $1, enterpriseID: $2, region: $3)
         }, now: @escaping @MainActor () -> Date = Date.init) {
        self.gate = gate
        self.read = read
        self.persist = persist
        self.region = region
        self.refresh = refresh
        self.now = now
    }

    enum ManagerError: LocalizedError {
        case notSignedIn
        case refreshExpired

        var errorDescription: String? {
            switch self {
            case .notSignedIn:
                return "Sign in to WorkBuddy China again to continue."
            case .refreshExpired:
                return "Your WorkBuddy China session expired. Please sign in again."
            }
        }
    }

    func validAccessToken(instanceId: String) async throws -> String {
        try Task.checkCancellation()
        guard let currentRegion = region(instanceId) else { throw ManagerError.notSignedIn }
        let gate = self.gate, read = self.read
        let (stamp, credentials) = await Task.detached(priority: .userInitiated) {
            gate.snapshot(instanceId: instanceId) { read(instanceId) }
        }.value
        try Task.checkCancellation()
        guard gate.isCurrent(stamp), region(instanceId) == currentRegion else { throw CancellationError() }
        guard let access = credentials["manual-oauth-token"], !access.isEmpty else {
            throw ManagerError.notSignedIn
        }
        let expiryString = credentials["workbuddy-access-expiry"]
        let expiry = expiryString.flatMap(TimeInterval.init)
        let hasRefresh = credentials["workbuddy-refresh-token"]?.isEmpty == false
        let timestamp = now().timeIntervalSince1970
        // Imported/manual access-only tokens have no OAuth expiry metadata.
        // Let the authenticated endpoint validate them. A known/invalid expiry
        // is NEVER treated as this manual-token exception.
        if !hasRefresh && expiryString == nil && credentials["workbuddy-refresh-expiry"] == nil { return access }
        let refreshExpiry = credentials["workbuddy-refresh-expiry"].flatMap(TimeInterval.init)
        let refreshExpired = refreshExpiry.map { !$0.isFinite || $0 <= timestamp } ?? false
        if let expiry, expiry.isFinite, expiry > timestamp,
           expiry > timestamp + 300 || !hasRefresh || refreshExpired { return access }
        if !hasRefresh { throw ManagerError.refreshExpired }

        if let existing = refreshTasks[instanceId], existing.stamp == stamp {
            let result = try await existing.task.value
            try Task.checkCancellation()
            guard gate.isCurrent(stamp), region(instanceId) == currentRegion else { throw CancellationError() }
            return result
        }
        refreshTasks[instanceId]?.task.cancel()
        let id = UUID()
        let task = Task<String, Error> {
            try await self.performRefresh(instanceId: instanceId, stamp: stamp,
                                          credentials: credentials, region: currentRegion)
        }
        refreshTasks[instanceId] = Flight(id: id, stamp: stamp, task: task)
        _ = await Task.detached(priority: .userInitiated) {
            gate.register(stamp, id: id) { task.cancel() }
        }.value
        defer {
            // An invalidated task may finish after a replacement refresh began.
            if refreshTasks[instanceId]?.id == id { refreshTasks[instanceId] = nil }
            // Cleanup also must not block UI behind another credential read.
            Task.detached { gate.unregister(stamp, id: id) }
        }
        let result = try await task.value
        try Task.checkCancellation()
        guard gate.isCurrent(stamp), region(instanceId) == currentRegion else { throw CancellationError() }
        return result
    }

    /// [T-workbuddy-401-retry] Renew the access token even though the stored
    /// expiry still looks valid.
    ///
    /// `validAccessToken` refreshes on a clock. WorkBuddy can revoke a token
    /// server-side before that clock says so, and an imported access-only
    /// token carries no expiry metadata at all (so it is always "valid").
    /// Both surface as HTTP 401 on a healthy account. The chat path already
    /// handled that through `oauthRefreshOnUnauthorized`; the model catalog
    /// never did, which is why "refresh models" could fail with 401 while
    /// conversations kept working. Callers that see a 401 ask for this once,
    /// then retry — a second 401 is a real auth failure and must surface.
    func forceRefreshAccessToken(instanceId: String) async throws -> String {
        try Task.checkCancellation()
        guard let currentRegion = region(instanceId) else { throw ManagerError.notSignedIn }
        let gate = self.gate, read = self.read
        let (stamp, credentials) = await Task.detached(priority: .userInitiated) {
            gate.snapshot(instanceId: instanceId) { read(instanceId) }
        }.value
        try Task.checkCancellation()
        guard gate.isCurrent(stamp), region(instanceId) == currentRegion else { throw CancellationError() }
        return try await performRefresh(instanceId: instanceId, stamp: stamp,
                                        credentials: credentials, region: currentRegion)
    }

    private func performRefresh(instanceId: String, stamp: WorkBuddyOAuthCredentialGate.Stamp,
                                credentials: [String: String], region originalRegion: WorkBuddyRegion) async throws -> String {
        try Task.checkCancellation()
        guard gate.isCurrent(stamp), region(instanceId) == originalRegion else { throw CancellationError() }
        guard let refreshToken = credentials["workbuddy-refresh-token"], !refreshToken.isEmpty else {
            throw ManagerError.notSignedIn
        }
        if let raw = credentials["workbuddy-refresh-expiry"] {
            guard let expiry = TimeInterval(raw), expiry.isFinite,
                  expiry > now().timeIntervalSince1970 else { throw ManagerError.refreshExpired }
        }
        let token = try await refresh(refreshToken, credentials["workbuddy-domain"],
                                      credentials["workbuddy-enterprise-id"], originalRegion)
        try Task.checkCancellation()
        guard !token.accessToken.isEmpty else { throw WorkBuddyChinaOAuthFlow.FlowError.missingToken }
        var values = ["manual-oauth-token": token.accessToken]
        let timestamp = now().timeIntervalSince1970
        values["workbuddy-access-expiry"] = String(token.expiresAt ?? timestamp + Double(token.expiresIn ?? 3600))
        if let rotated = token.refreshToken, !rotated.isEmpty { values["workbuddy-refresh-token"] = rotated }
        if let expiry = token.refreshExpiresAt { values["workbuddy-refresh-expiry"] = String(expiry) }
        else if let seconds = token.refreshExpiresIn { values["workbuddy-refresh-expiry"] = String(timestamp + Double(seconds)) }
        if let domain = token.domain, !domain.isEmpty { values["workbuddy-domain"] = domain }

        // The gate still owns compare + all rotated fields atomically. Move
        // slow Keychain work off MainActor; config mutations invalidate the
        // same stamp synchronously, including disable/retype/removal.
        guard region(instanceId) == originalRegion else { throw CancellationError() }
        let gate = self.gate, read = self.read, persist = self.persist
        let rotation = values
        let committed = await Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return false }
            return gate.commit(stamp, write: {
                guard read(instanceId) == credentials else { return false }
                persist(instanceId, rotation, /* preservesWorkBuddyCheckIn: true */ true)
                return true
            })
        }.value
        try Task.checkCancellation()
        guard committed, gate.isCurrent(stamp), region(instanceId) == originalRegion else { throw CancellationError() }
        return token.accessToken
    }
}
