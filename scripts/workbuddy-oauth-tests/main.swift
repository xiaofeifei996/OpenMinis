import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// App-only dependencies, NOT replacements for the production manager/Flow/gate.
// Injected paths below must never reach these default persistence adapters.
enum ProviderKeychainHelper {
    static func loadOAuthString(instanceId: String, account: String) -> String? { fatalError("unexpected Keychain read") }
    static func writeWorkBuddyOAuthRotation(_ values: [String: String], instanceId: String,
                                            preservesWorkBuddyCheckIn: Bool) { fatalError("unexpected Keychain write") }
}
enum ProviderType { case workBuddyChina, workBuddyAI, other }
enum CredentialType { case oauth, apiKey }
struct ProviderInstance {
    var providerType: ProviderType
    var credentialType: CredentialType
    var isEnabled: Bool
}
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    func instance(for id: String) -> ProviderInstance? { fatalError("unexpected app config read") }
}
struct LLMModel {
    enum Modality { case textOnly }
    init(id: String, displayName: String, provider: String, modalityOverride: Modality,
         contextWindow: Int, supportsReasoning: Bool) {}
}

struct FixtureError: Error { let message: String }
func expect(_ value: Bool, _ message: String) throws {
    if !value { throw FixtureError(message: message) }
}
@MainActor func eventually(_ message: String, _ predicate: () -> Bool) async throws {
    for _ in 0..<10_000 {
        if predicate() { return }
        await Task.yield()
    }
    throw FixtureError(message: "did not reach: " + message)
}
func resultIsCancelled(_ task: Task<String, Error>) async throws {
    do { _ = try await task.value; throw FixtureError(message: "stale task succeeded") }
    catch is CancellationError {} // transport intentionally ignores cancellation
}
func token(_ access: String = "rotated-access") -> WorkBuddyChinaOAuthFlow.Token {
    .init(accessToken: access, refreshToken: "rotated-refresh", expiresIn: 3600,
          expiresAt: nil, refreshExpiresIn: 7200, refreshExpiresAt: nil,
          domain: "rotated-domain", tokenType: "Bearer")
}

// Mutable bytes are accessed ONLY inside the real gate, including detached writes.
final class MemoryCredentials: @unchecked Sendable {
    var writes = 0
    var preserved = true
    var values: [String: String] = [
        "manual-oauth-token": "old-access", "workbuddy-refresh-token": "old-refresh",
        "workbuddy-access-expiry": "900", "workbuddy-refresh-expiry": "9000",
        "workbuddy-domain": "old-domain", "workbuddy-user-id": "old-uid"
    ]
}
@MainActor final class Harness {
    let gate = WorkBuddyOAuthCredentialGate()
    let bytes = MemoryCredentials()
    var active = true
    var currentRegion: WorkBuddyRegion = .china
    var calls = 0
    var writes: Int { gate.snapshot(instanceId: "a") { bytes.writes }.1 }
    var preserved: Bool { gate.snapshot(instanceId: "a") { bytes.preserved }.1 }
    var pending: [Int: CheckedContinuation<WorkBuddyChinaOAuthFlow.Token, Error>] = [:]
    lazy var manager = WorkBuddyChinaOAuthManager(
        gate: gate, read: { [bytes] _ in bytes.values },
        persist: { [bytes] _, values, preserve in
            bytes.writes += 1
            bytes.preserved = bytes.preserved && preserve
            bytes.values.merge(values) { _, new in new }
        }, region: { _ in self.active ? self.currentRegion : nil },
        refresh: { refresh, domain, enterprise, region in
            self.calls += 1
            let call = self.calls
            // No cancellation handler: prove a late successful transport result
            // still cannot restore/overwrite any field after revocation.
            return try await withCheckedThrowingContinuation { self.pending[call] = $0 }
        }, now: { Date(timeIntervalSince1970: 1000) })
    func start() -> Task<String, Error> {
        Task { try await manager.validAccessToken(instanceId: "a") }
    }
    func finish(_ call: Int, _ result: Result<WorkBuddyChinaOAuthFlow.Token, Error> = .success(token())) {
        pending.removeValue(forKey: call)!.resume(with: result)
    }
    func values() -> [String: String] { gate.snapshot(instanceId: "a") { bytes.values }.1 }
    func set(_ values: [String: String]) { gate.mutate(instanceId: "a") { bytes.values = values } }
}

/// A fully local URLProtocol lets fixtures exercise the REAL Flow.refreshToken,
/// requestJSON, HTTP errors and Token parsing without any outgoing connection.
final class OfflineURLProtocol: URLProtocol {
    static var status = 200
    static var body = Data()
    static var transportError: URLError?
    static var sawRefreshHeaders = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.sawRefreshHeaders = request.httpMethod == "POST"
            && request.value(forHTTPHeaderField: "X-Refresh-Token") == "fixture-refresh"
            && request.url?.path == "/v2/plugin/auth/token/refresh"
        if let error = Self.transportError {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct OAuthFixtures {
    @MainActor static func main() async throws {
        var passed = 0
        func test(_ name: String, _ run: @MainActor () async throws -> Void) async throws {
            try await run()
            passed += 1
            print("PASS OAuth runtime:", name)
        }
        try await test("Remove from non-MainActor synchronously revokes and prevents ALL late field writes") {
            let h = Harness(), task = h.start()
            try await eventually("refresh entered") { h.calls == 1 }
            let gate = h.gate, bytes = h.bytes
            await Task.detached { gate.mutate(instanceId: "a") { bytes.values.removeAll() } }.value
            h.finish(1)
            try await resultIsCancelled(task)
            try expect(h.writes == 0 && h.values().isEmpty, "Remove resurrected a field")
        }
        try await test("manual replacement remains intact after old refresh completes") {
            let h = Harness(), task = h.start()
            try await eventually("refresh entered") { h.calls == 1 }
            h.set(["manual-oauth-token": "new-account-access"])
            h.finish(1)
            try await resultIsCancelled(task)
            try expect(h.writes == 0 && h.values() == ["manual-oauth-token": "new-account-access"], "replacement overwritten")
            let access = try await h.manager.validAccessToken(instanceId: "a")
            try expect(access == "new-account-access" && h.calls == 1, "replacement tried old refresh")
        }
        try await test("UID/domain/enterprise and refresh-token changes each invalidate pending refresh") {
            for field in ["workbuddy-user-id", "workbuddy-domain", "workbuddy-enterprise-id", "workbuddy-refresh-token"] {
                let h = Harness(), task = h.start()
                try await eventually("refresh entered") { h.calls == 1 }
                h.gate.mutate(instanceId: "a") { h.bytes.values[field] = "new-account" }
                let expected = h.values()
                h.finish(1)
                try await resultIsCancelled(task)
                try expect(h.writes == 0 && h.values() == expected, "field mutation overwritten: " + field)
            }
        }
        try await test("instance deletion prevents all writes even with credentials retained") {
            let h = Harness(), task = h.start()
            try await eventually("refresh entered") { h.calls == 1 }
            h.active = false
            h.gate.invalidate(instanceId: "a")
            let expected = h.values()
            h.finish(1)
            try await resultIsCancelled(task)
            try expect(h.writes == 0 && h.values() == expected, "deleted instance wrote credentials")
        }
        try await test("instance eligibility and region rechecked after await even without reset callback") {
            for changeRegion in [false, true] {
                let h = Harness(), task = h.start()
                try await eventually("refresh entered") { h.calls == 1 }
                if changeRegion { h.currentRegion = .international } else { h.active = false }
                h.finish(1)
                try await resultIsCancelled(task)
                try expect(h.writes == 0, "stale instance accepted")
            }
        }
        try await test("normal concurrent callers share one flight; rotation preserves generation and check-in") {
            let h = Harness(), first = h.start(), second = h.start()
            try await eventually("refresh entered") { h.calls == 1 }
            for _ in 0..<30 { await Task.yield() }
            let before = h.gate.snapshot(instanceId: "a") { () }.0
            h.finish(1)
            let a = try await first.value, b = try await second.value
            let after = h.gate.snapshot(instanceId: "a") { () }.0
            try expect(a == "rotated-access" && b == a && h.calls == 1 && h.writes == 1, "not singleflight")
            try expect(before == after && h.preserved, "rotation reset epoch/check-in")
            try expect(h.values()["workbuddy-refresh-token"] == "rotated-refresh", "refresh not rotated")
        }
        try await test("old flight cleanup cannot remove replacement flight or its cancellation hook") {
            let h = Harness(), old = h.start()
            try await eventually("first refresh") { h.calls == 1 }
            var updated = h.values()
            updated["manual-oauth-token"] = "replacement-access"
            updated["workbuddy-refresh-token"] = "replacement-refresh"
            h.set(updated)
            let replacement = h.start()
            try await eventually("replacement refresh") { h.calls == 2 }
            h.finish(1)
            try await resultIsCancelled(old)
            let joined = h.start()
            for _ in 0..<50 { await Task.yield() }
            try expect(h.calls == 2, "old cleanup removed new flight")
            // A later revocation must still cancel the replacement's task.
            h.gate.invalidate(instanceId: "a")
            h.finish(2)
            try await resultIsCancelled(replacement)
            try await resultIsCancelled(joined)
            try expect(h.writes == 0, "new flight lost its revocation hook")
        }
        try await test("credential snapshot check rejects external changes without generation update") {
            let h = Harness(), task = h.start()
            try await eventually("refresh entered") { h.calls == 1 }
            // Simulate an iCloud Keychain update outside our helper. This is a
            // fixture-only raw change with no concurrent read at this point.
            h.bytes.values["workbuddy-user-id"] = "external-uid"
            h.finish(1)
            try await resultIsCancelled(task)
            try expect(h.writes == 0, "snapshot mismatch accepted")
        }
        try await test("access-only imports return bearer for endpoint authentication without refresh") {
            let h = Harness()
            h.set(["manual-oauth-token": "imported-access"])
            let access = try await h.manager.validAccessToken(instanceId: "a")
            try expect(access == "imported-access" && h.calls == 0 && h.writes == 0, "manual bearer rejected")
        }
        try await test("known future access expiry remains usable without refresh, including safety margin") {
            let h = Harness()
            h.set(["manual-oauth-token": "access", "workbuddy-access-expiry": "1001"])
            let access = try await h.manager.validAccessToken(instanceId: "a")
            try expect(access == "access" && h.calls == 0, "valid bearer prematurely expired")
        }
        try await test("known expired or invalid OAuth metadata never falls through to manual bearer") {
            for metadata in [["workbuddy-access-expiry": "999"], ["workbuddy-access-expiry": "bad"],
                             ["workbuddy-access-expiry": "nan"], ["workbuddy-refresh-expiry": "999"]] {
                let h = Harness()
                h.set(metadata.merging(["manual-oauth-token": "expired-access"]) { _, new in new })
                do {
                    _ = try await h.manager.validAccessToken(instanceId: "a")
                    throw FixtureError(message: "expired OAuth treated as static bearer")
                } catch WorkBuddyChinaOAuthManager.ManagerError.refreshExpired {}
                try expect(h.calls == 0 && h.writes == 0, "unexpected transport/write")
            }
        }
        try await test("expired refresh plus expired access fails, but still-valid access can finish its lifetime") {
            let h = Harness()
            var values = h.values()
            values["workbuddy-refresh-expiry"] = "999"
            h.set(values)
            do {
                _ = try await h.manager.validAccessToken(instanceId: "a")
                throw FixtureError(message: "expired refresh accepted")
            } catch WorkBuddyChinaOAuthManager.ManagerError.refreshExpired {}
            values["workbuddy-access-expiry"] = "1001"
            h.set(values)
            let access = try await h.manager.validAccessToken(instanceId: "a")
            try expect(access == "old-access" && h.calls == 0, "unexpired access rejected")
        }
        try await test("refresh network failure keeps credentials; next request starts clean flight") {
            let h = Harness(), first = h.start()
            let before = h.values()
            try await eventually("refresh entered") { h.calls == 1 }
            h.finish(1, .failure(URLError(.notConnectedToInternet)))
            do { _ = try await first.value; throw FixtureError(message: "network failure swallowed") }
            catch let error as URLError {
                try expect(try WorkBuddyCheckInOAuthError.failure(error) == .network, "network mapped auth")
            }
            try expect(h.writes == 0 && h.values() == before, "network deleted credentials")
            let next = h.start()
            try await eventually("retry refresh") { h.calls == 2 }
            h.finish(2)
            _ = try await next.value
            try expect(h.writes == 1, "failure stuck flight")
        }
        try await test("gate cleanup uses task identity and cancellation happens outside lock") {
            let gate = WorkBuddyOAuthCredentialGate()
            let old = gate.snapshot(instanceId: "a") { () }.0
            gate.invalidate(instanceId: "a")
            let fresh = gate.snapshot(instanceId: "a") { () }.0
            let oldID = UUID(), newID = UUID()
            var cancels = 0
            gate.register(fresh, id: newID) {
                // Reenter: deadlocks if callbacks run with the gate locked.
                _ = gate.isCurrent(fresh)
                cancels += 1
            }
            gate.unregister(old, id: oldID)
            gate.invalidate(instanceId: "a")
            try expect(cancels == 1, "old cleanup removed fresh cancellation")
            var staleCancelled = false
            gate.register(old, id: oldID) { staleCancelled = true }
            try expect(staleCancelled, "registered obsolete epoch")
        }
        try await test("generation check and complete rotation are atomic against concurrent manual replacement") {
            for _ in 0..<200 {
                let gate = WorkBuddyOAuthCredentialGate(), bytes = MemoryCredentials()
                let stamp = gate.snapshot(instanceId: "a") { () }.0
                async let committed = Task.detached {
                    gate.commit(stamp) {
                        bytes.values = ["manual-oauth-token": "stale-access", "workbuddy-refresh-token": "stale-refresh"]
                        return true
                    }
                }.value
                async let replaced: Void = Task.detached {
                    gate.mutate(instanceId: "a") { bytes.values = ["manual-oauth-token": "new-access"] }
                }.value
                _ = await (committed, replaced)
                let values = gate.snapshot(instanceId: "a") { bytes.values }.1
                try expect(values == ["manual-oauth-token": "new-access"], "check/write race restored old field")
                try expect(!gate.commit(stamp) { bytes.values.removeAll(); return true }, "old commit accepted")
            }
        }
        try await test("safe classifier distinguishes authentication network server and malformed errors") {
            let cases: [(Error, WorkBuddyCheckInEngine.Failure)] = [
                (WorkBuddyChinaOAuthManager.ManagerError.notSignedIn, .authentication),
                (WorkBuddyChinaOAuthManager.ManagerError.refreshExpired, .authentication),
                (URLError(.notConnectedToInternet), .network), (URLError(.timedOut), .network),
                (WorkBuddyChinaOAuthFlow.FlowError.http(status: 401), .authentication),
                (WorkBuddyChinaOAuthFlow.FlowError.http(status: 403), .authentication),
                (WorkBuddyChinaOAuthFlow.FlowError.http(status: 500), .server),
                (WorkBuddyChinaOAuthFlow.FlowError.server(code: 11201, message: "SECRET BODY"), .authentication),
                (WorkBuddyChinaOAuthFlow.FlowError.server(code: 500, message: "SECRET BODY"), .server),
                (WorkBuddyChinaOAuthFlow.FlowError.invalidResponse, .invalidResponse),
                (WorkBuddyChinaOAuthFlow.FlowError.missingToken, .invalidResponse),
                (WorkBuddyChinaOAuthFlow.FlowError.timeout, .network),
                (FixtureError(message: "SECRET BODY"), .invalidResponse)
            ]
            for (error, expected) in cases {
                let safe = try WorkBuddyCheckInOAuthError.failure(error)
                try expect(safe == expected && !safe.rawValue.contains("SECRET"), "unsafe or incorrect classification")
            }
            for cancelled in [CancellationError() as Error, URLError(.cancelled) as Error] {
                do {
                    _ = try WorkBuddyCheckInOAuthError.failure(cancelled)
                    throw FixtureError(message: "cancellation converted to failure")
                } catch is CancellationError {}
            }
        }
        try await test("real Flow refresh uses injected URLProtocol and parses rotation") {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [OfflineURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            OfflineURLProtocol.status = 200
            OfflineURLProtocol.transportError = nil
            OfflineURLProtocol.body = Data(#"{"code":0,"data":{"accessToken":"fixture-access","refreshToken":"fixture-rotated","expiresIn":3600,"refreshExpiresIn":7200}}"#.utf8)
            let result = try await WorkBuddyChinaOAuthFlow.refreshToken("fixture-refresh", domain: nil, session: session)
            try expect(result.accessToken == "fixture-access" && result.refreshToken == "fixture-rotated"
                       && result.expiresIn == 3600 && OfflineURLProtocol.sawRefreshHeaders, "real Flow refresh contract")
        }
        try await test("real Flow HTTP 401/403/503, business rejection, invalid JSON and offline errors remain distinct") {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [OfflineURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            for (status, expected) in [(401, WorkBuddyCheckInEngine.Failure.authentication), (403, .authentication), (503, .server)] {
                OfflineURLProtocol.status = status
                OfflineURLProtocol.body = Data("SECRET BODY".utf8)
                do {
                    _ = try await WorkBuddyChinaOAuthFlow.refreshToken("fixture-refresh", domain: nil, session: session)
                    throw FixtureError(message: "HTTP failure accepted")
                } catch let error as WorkBuddyChinaOAuthFlow.FlowError {
                    try expect(try WorkBuddyCheckInOAuthError.failure(error) == expected, "HTTP misclassification")
                }
            }
            OfflineURLProtocol.status = 200
            for (body, expected) in [(#"{"code":11201,"msg":"SECRET BODY"}"#, WorkBuddyCheckInEngine.Failure.authentication),
                                      (#"{"code":999,"msg":"SECRET BODY"}"#, .server), ("garbage", .invalidResponse),
                                      (#"{"code":0,"data":{}}"#, .invalidResponse)] {
                OfflineURLProtocol.body = Data(body.utf8)
                do {
                    _ = try await WorkBuddyChinaOAuthFlow.refreshToken("fixture-refresh", domain: nil, session: session)
                    throw FixtureError(message: "bad response accepted")
                } catch let error as WorkBuddyChinaOAuthFlow.FlowError {
                    try expect(try WorkBuddyCheckInOAuthError.failure(error) == expected, "business/parse misclassification")
                }
            }
            OfflineURLProtocol.transportError = URLError(.notConnectedToInternet)
            defer { OfflineURLProtocol.transportError = nil }
            do {
                _ = try await WorkBuddyChinaOAuthFlow.refreshToken("fixture-refresh", domain: nil, session: session)
                throw FixtureError(message: "offline failure accepted")
            } catch let error as URLError {
                try expect(try WorkBuddyCheckInOAuthError.failure(error) == .network, "offline mapped authentication")
            }
        }
        print("PASS \(passed) OAuth production runtime fixture cases")
    }
}
