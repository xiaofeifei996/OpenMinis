import Foundation

/// Account-level cooldown gate for Raccoon (小浣熊).
///
/// `200108` / `200109` are NOT rate limits: the upstream has flagged the whole
/// account as "异常调用或非官方客户端访问" and says the restriction lifts on its
/// own after a few hours. Two facts make a naive retry actively harmful:
///
///   * every request sent while the account is flagged is a NEW instance of the
///     suspicious traffic that earned the flag, so retrying extends the ban;
///   * the flag is per ACCOUNT, so falling back to a sibling model on the same
///     provider instance hits the same wall and pays the same penalty.
///
/// This gate therefore holds a per-instance deadline and lets callers fail
/// locally — no network request — until it expires. It is deliberately in
/// memory only: an app restart must not resurrect a ban window we guessed at,
/// and the first real request after a restart is the honest way to find out.
///
/// The window is a conservative lower bound, not a promise: the vendor only says
/// "几小时". The sibling code `200108` is measured (n=36) to lift within 24h at a
/// median of ~6.5h, so 12h is used for it and 4h — the "几小时" floor — for the
/// heavier `200109`. Same shape as the independent Coding2API client.
///
/// Deliberately non-isolated with a lock: request building and error mapping run
/// off the main actor, and a gate that could only be read on the main actor
/// would either be skipped or force an actor hop into the request path.
final class RaccoonAccountGate: @unchecked Sendable {
    static let shared = RaccoonAccountGate()
    private init() {}

    /// Lower bound for a `200109` ban ("非官方客户端访问", the heavier tier).
    static let restrictedFloor: TimeInterval = 4 * 3600
    /// Lower bound for a `200108` ban ("存在异常调用"). Measured median 388 min,
    /// all of 36 samples inside 24h, so 12h avoids probing while still banned.
    static let suspiciousFloor: TimeInterval = 12 * 3600

    /// Business codes that mean "the account is flagged", not "slow down".
    static let riskControlCodes: Set<Int> = [200108, 200109]

    private let lock = NSLock()
    private var blockedUntil: [String: Date] = [:]

    /// Remaining cooldown for `instanceId`, or nil when the account is usable.
    func remaining(instanceId: String) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        guard let until = blockedUntil[instanceId] else { return nil }
        let left = until.timeIntervalSinceNow
        if left <= 0 {
            blockedUntil.removeValue(forKey: instanceId)
            return nil
        }
        return left
    }

    /// Record a ban for `instanceId`. A shorter new window never shortens an
    /// existing one: two hits in a row mean the account is worse off, not better.
    func block(instanceId: String, code: Int?, retryAfter: TimeInterval?) {
        let fallback = (code == 200108) ? Self.suspiciousFloor : Self.restrictedFloor
        let window = max(retryAfter ?? 0, fallback)
        let until = Date().addingTimeInterval(window)
        lock.lock()
        defer { lock.unlock() }
        if let existing = blockedUntil[instanceId], existing >= until { return }
        blockedUntil[instanceId] = until
    }

    /// Forget a ban — only after the upstream has actually answered a request
    /// successfully, which proves the restriction lifted early.
    func clear(instanceId: String) {
        lock.lock()
        defer { lock.unlock() }
        blockedUntil.removeValue(forKey: instanceId)
    }

    #if DEBUG
    func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        blockedUntil.removeAll()
    }
    #endif
}
