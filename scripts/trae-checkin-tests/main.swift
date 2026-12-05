import Foundation

// Deterministic fixtures compile REAL production protocol/engine/gate. All
// strings below are synthetic; no URLSession, Keychain or live requests.
private typealias Wire = TraeCheckInProtocol
private func reply(_ json: String, _ status: Int = 200) -> Wire.Reply {
    Wire.Reply(status: status, data: Data(json.utf8))
}
private func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    precondition(condition(), label)
}
private func fails(_ expected: Wire.Failure? = nil, _ body: () throws -> Void) {
    do { try body(); preconditionFailure("Expected failure") }
    catch { if let expected { expect(error as? Wire.Failure == expected, "failure classification") } }
}
@MainActor
private final class Harness {
    var accounts: [String: TraeCheckInEngine.Account] = [:]
    var replies: [Wire.Reply]
    var endpoints: [String] = []
    var hook: ((TraeCheckInEngine.Account, Wire.Endpoint) async throws -> Void)?
    lazy var engine = TraeCheckInEngine(account: { self.accounts[$0] }, transport: { acc, endpoint in
        self.endpoints.append(acc.id + ":" + endpoint.rawValue)
        try await self.hook?(acc, endpoint)
        guard !self.replies.isEmpty else { throw Wire.Failure.network }
        return self.replies.removeFirst()
    })
    init(_ replies: [Wire.Reply]) {
        self.replies = replies
        accounts["a"] = .init(id: "a", identity: "synthetic-a", generation: UUID(), configuration: UUID())
    }
}

// Production config adapter fixture. Assignments use the SAME apply entry as
// ProviderConfigStore.config.didSet; accounts come from that adapter, not
// hand-written replacement identity/configuration strings.
@MainActor
private final class ConfigurationHarness {
    typealias Configuration = TraeCheckInConfigurationGate.Configuration
    let credentials = TraeCheckInCredentialGate()
    lazy var configurationGate = TraeCheckInConfigurationGate(credentials: credentials)
    var configurations: [Configuration] = [] {
        didSet {
            configurationGate.apply(previous: oldValue, current: configurations) { id in
                self.preparations[id] = nil
                self.resolutions[id] = nil
                self.engine.reset(id)
            }
        }
    }
    var preparations: [String: UUID] = [:]
    var resolutions: [String: TraeCheckInEngine.Account] = [:]
    var endpoints: [String] = []
    var cancellations = 0
    var suspendedStatus: CheckedContinuation<Wire.Reply, Never>?
    lazy var engine = TraeCheckInEngine(account: { self.currentAccount($0) }, transport: { acc, endpoint in
        self.endpoints.append(acc.id + ":" + endpoint.rawValue)
        let stamp = self.credentials.stamp(acc.id)
        let flight = UUID()
        expect(self.credentials.register(stamp, flight: flight, cancel: {
            // Re-entering the short lock detects cancellation-under-lock.
            _ = self.credentials.stamp(acc.id)
            self.cancellations += 1
        }), "fixture flight registered")
        defer { self.credentials.unregister(stamp, flight: flight) }
        // Deliberately ignores cancellation until the test returns status.
        return await withCheckedContinuation { self.suspendedStatus = $0 }
    })
    static func config(_ id: String = "a", provider: String = "trae", credential: String = "oauth",
                       enabled: Bool = true, customURL: String? = nil) -> Configuration {
        .init(id: id, providerType: provider, credentialType: credential,
              isEnabled: enabled, customBaseURL: customURL)
    }
    init() { configurations = [Self.config(), Self.config("b")] }
    func prepare(_ id: String) {
        guard let config = configurations.first(where: { $0.id == id }),
              let epoch = configurationGate.generation(for: config) else { return }
        resolutions[id] = .init(id: id, identity: "synthetic-" + id,
                                generation: credentials.stamp(id).generation, configuration: epoch)
    }
    func currentAccount(_ id: String) -> TraeCheckInEngine.Account? {
        guard let account = resolutions[id],
              let config = configurations.first(where: { $0.id == id }),
              configurationGate.generation(for: config) == account.configuration,
              credentials.stamp(id).generation == account.generation else { return nil }
        return account
    }
    func waitForStatus() async {
        for _ in 0..<1000 {
            if suspendedStatus != nil { return }
            await Task.yield()
        }
        preconditionFailure("status did not suspend")
    }
}

@MainActor
private func configurationCycle(_ intermediate: ConfigurationHarness.Configuration?) async {
    let h = ConfigurationHarness()
    h.prepare("a")
    h.prepare("b")
    let old = h.currentAccount("a")!
    let other = h.currentAccount("b")!
    let oldStamp = h.credentials.stamp("a")
    let otherStamp = h.credentials.stamp("b")
    h.preparations["a"] = UUID()
    h.preparations["b"] = UUID()
    let unrelatedPreparation = h.preparations["b"]
    var unrelatedCancelled = false
    h.credentials.register(otherStamp, flight: UUID(), cancel: { unrelatedCancelled = true })
    let run = Task { await h.engine.run("a", intent: .manual) }
    await h.waitForStatus()
    // No await/reconcile/save between assignments: the original High ABA.
    h.configurations = (intermediate.map { [$0] } ?? []) + [ConfigurationHarness.config("b")]
    expect(h.preparations["a"] == nil && h.resolutions["a"] == nil, "synchronous preparation/resolution revocation")
    expect(h.cancellations == 1 && !h.credentials.isCurrent(oldStamp), "synchronous flight cancellation")
    h.configurations = [ConfigurationHarness.config(), ConfigurationHarness.config("b")]
    expect(h.configurationGate.generation(for: h.configurations[0]) != old.configuration, "ABA epoch retained")
    expect(h.currentAccount("b") == other && h.credentials.isCurrent(otherStamp)
           && h.preparations["b"] == unrelatedPreparation && !unrelatedCancelled, "unrelated instance untouched")
    let continuation = h.suspendedStatus!
    h.suspendedStatus = nil
    continuation.resume(returning: reply("{\"checked_in\":false}"))
    await run.value
    expect(h.endpoints == ["a:status"], "stale false sends zero claims")
    expect(h.engine.record("a") == nil && !h.engine.busy("a"), "stale false never published")
    h.prepare("a")
    expect(h.currentAccount("a")?.configuration != old.configuration, "new preparation uses new epoch")
}

@main
struct TraeCheckInFixtures {
    @MainActor
    static func main() async throws {
        var cases = 0
        func test(_ name: String, _ body: () async throws -> Void) async rethrows {
            try await body(); cases += 1; print("PASS Swift: " + name)
        }
        await test("flat true and false") {
            expect((try? Wire.checkedIn(reply("{\"checked_in\":true}"))) == true, "literal true")
            expect((try? Wire.checkedIn(reply("{\"checked_in\":false}"))) == false, "literal false")
        }
        await test("nested data") {
            expect((try? Wire.checkedIn(reply("{\"code\":0,\"data\":{\"checked_in\":false}}"))) == false, "nested")
        }
        await test("missing checked_in") {
            fails(.invalidResponse) { _ = try Wire.checkedIn(reply("{\"code\":0}")) }
        }
        await test("numeric boolean rejected") {
            for value in ["0", "1", "0.0"] {
                fails(.invalidResponse) { _ = try Wire.checkedIn(reply("{\"checked_in\":" + value + "}")) }
            }
        }
        await test("string boolean rejected") {
            fails(.invalidResponse) { _ = try Wire.checkedIn(reply("{\"checked_in\":\"false\"}")) }
        }
        await test("null boolean rejected") {
            fails(.invalidResponse) { _ = try Wire.checkedIn(reply("{\"checked_in\":null}")) }
        }
        await test("malformed JSON and non-object") {
            for json in ["bad", "[]", "null", "true"] {
                fails(.invalidResponse) { _ = try Wire.checkedIn(reply(json)) }
            }
        }
        await test("HTTP failures never authorize status") {
            for status in [201, 302, 429, 500] {
                fails(.server) { _ = try Wire.checkedIn(reply("{\"checked_in\":false}", status)) }
            }
        }
        await test("HTTP auth status") {
            for status in [401, 403] {
                fails(.authentication) { _ = try Wire.checkedIn(reply("not JSON", status)) }
            }
        }
        await test("auth code flat and nested") {
            for json in ["{\"code\":1001}", "{\"data\":{\"code\":1001}}"] {
                fails(.authentication) { _ = try Wire.checkedIn(reply(json)) }
            }
        }
        await test("auth message classified without reflecting it") {
            fails(.authentication) { _ = try Wire.checkedIn(reply("{\"message\":\"Please Authenticate secret-placeholder\"}")) }
        }
        await test("nonzero status code") {
            fails(.server) { _ = try Wire.checkedIn(reply("{\"code\":9095,\"checked_in\":false}")) }
        }
        await test("wrong code type") {
            for value in ["false", "\"0\"", "null", "0.5"] {
                fails(.invalidResponse) { _ = try Wire.checkedIn(reply("{\"code\":" + value + ",\"checked_in\":false}")) }
            }
        }
        await test("malformed data envelope rejected") {
            for value in ["null", "[]", "false"] {
                fails(.invalidResponse) { _ = try Wire.checkedIn(reply("{\"data\":" + value + ",\"checked_in\":false}")) }
            }
        }
        await test("contradictory envelope rejected") {
            fails(.invalidResponse) { _ = try Wire.checkedIn(reply("{\"checked_in\":true,\"data\":{\"checked_in\":false}}")) }
        }
        await test("claim only HTTP200 code0") {
            expect((try? Wire.acceptedClaim(reply("{\"code\":0}"))) != nil, "accepted")
            fails(.invalidResponse) { try Wire.acceptedClaim(reply("{}")) }
            fails(.server) { try Wire.acceptedClaim(reply("{\"code\":9095}")) }
            fails(.server) { try Wire.acceptedClaim(reply("{\"code\":0}", 302)) }
        }
        await test("claim nested error cannot hide") {
            fails(.authentication) { try Wire.acceptedClaim(reply("{\"code\":0,\"data\":{\"code\":1001}}")) }
            fails(.server) { try Wire.acceptedClaim(reply("{\"code\":0,\"data\":{\"code\":9095}}")) }
        }
        await test("oversize response rejected") {
            fails(.invalidResponse) { _ = try Wire.checkedIn(reply(String(repeating: " ", count: 1_048_577))) }
        }
        await test("credit semantics not inferred") {
            expect((try? Wire.checkedIn(reply("{\"checked_in\":false,\"credits\":999,\"extra_credits\":5,\"did_checked_in\":true}"))) == false, "only checked_in")
        }
        await test("fixed request mapping") {
            let credential = Wire.Credential(token: "synthetic-jwt", deviceID: "synthetic-device", site: "china", gate: "https://api.trae.cn", apiOrigin: "https://trae-api-cn.mchost.guru")
            for endpoint in [Wire.Endpoint.status, .claim] {
                let request = try! Wire.request(endpoint, credential: credential)
                expect(request.url?.absoluteString == "https://api.trae.cn/trae/api/v2/ug/checkin_credits/" + endpoint.rawValue, "fixed URL")
                expect(request.httpMethod == "POST" && request.httpBody == Data("{\"req_source\":2}".utf8), "body")
                expect(request.value(forHTTPHeaderField: "Authorization") == "Cloud-IDE-JWT synthetic-jwt", "auth")
                expect(request.value(forHTTPHeaderField: "x-device-id") == "synthetic-device", "device")
                expect(request.value(forHTTPHeaderField: "x-app-type") == "trae", "app")
                expect(request.value(forHTTPHeaderField: "x-user-region") == "CN", "region")
                expect(request.value(forHTTPHeaderField: "Origin") == "https://www.trae.cn", "origin")
                expect(request.value(forHTTPHeaderField: "Referer") == "https://www.trae.cn/", "referer")
                expect(!request.httpShouldHandleCookies, "no cookies")
            }
        }
        await test("unknown/international/invalid identity never builds request") {
            for site in ["", "CN", "international", "unknown"] {
                let credential = Wire.Credential(token: "synthetic", deviceID: "device", site: site, gate: "https://api.trae.cn", apiOrigin: "https://trae-api-cn.mchost.guru")
                fails(.unsupportedAccount) { _ = try Wire.request(.status, credential: credential) }
            }
            for token in ["", "Bearer abc", "Cloud-IDE-JWT abc", "abc\r\nx-secret:bad"] {
                let credential = Wire.Credential(token: token, deviceID: "device", site: "china", gate: "https://api.trae.cn", apiOrigin: "https://trae-api-cn.mchost.guru")
                fails(.unsupportedAccount) { _ = try Wire.request(.claim, credential: credential) }
            }
            for (device,gate,origin) in [("","https://api.trae.cn","https://trae-api-cn.mchost.guru"), ("device","https://attacker.invalid","https://trae-api-cn.mchost.guru"), ("device","https://api.trae.cn","https://coresg-normal.trae.ai")] {
                let credential = Wire.Credential(token: "synthetic", deviceID: device, site: "china", gate: gate, apiOrigin: origin)
                fails(.unsupportedAccount) { _ = try Wire.request(.status, credential: credential) }
            }
        }
        await test("already checked never claims") {
            let h = Harness([reply("{\"checked_in\":true}")])
            await h.engine.run("a", intent: .manual)
            expect(h.endpoints == ["a:status"], "no claim")
            expect(h.engine.record("a")?.checkedIn == true, "server observation")
        }
        await test("status-only false never claims") {
            let h = Harness([reply("{\"checked_in\":false}")])
            await h.engine.run("a", intent: .status)
            expect(h.endpoints == ["a:status"], "read only")
            expect(h.engine.record("a")?.checkedIn == false, "literal false")
        }
        await test("manual false claim then recheck true") {
            let h = Harness([reply("{\"checked_in\":false}"), reply("{\"code\":0}"), reply("{\"checked_in\":true}")])
            await h.engine.run("a", intent: .manual)
            expect(h.endpoints == ["a:status", "a:claim", "a:status"], "two phase")
            expect(h.engine.record("a")?.checkedIn == true, "confirmed")
        }
        await test("status failure or unknown never claims") {
            for r in [reply("{}"),reply("{\"checked_in\":false}",500),reply("{\"code\":1001}"),reply("{\"checked_in\":0}"),reply("{\"code\":9095,\"checked_in\":false}")] {
                let h = Harness([r])
                await h.engine.run("a", intent: .manual)
                expect(h.endpoints == ["a:status"], "failure cannot mutate")
                expect(h.engine.record("a")?.checkedIn == nil, "unknown not success")
            }
        }
        await test("claim 9095 remains failure") {
            let h = Harness([reply("{\"checked_in\":false}"), reply("{\"code\":9095}")])
            await h.engine.run("a", intent: .manual)
            expect(h.endpoints == ["a:status", "a:claim"], "no success fallback")
            expect(h.engine.record("a")?.error == .server && h.engine.record("a")?.checkedIn == nil, "9095 failure")
        }
        await test("postclaim false is unconfirmed") {
            let h = Harness([reply("{\"checked_in\":false}"),reply("{\"code\":0}"),reply("{\"checked_in\":false}")])
            await h.engine.run("a", intent: .manual)
            expect(h.engine.record("a")?.error == .unconfirmed, "not inferred success")
            expect(h.engine.record("a")?.checkedIn == nil, "no stale status")
        }
        await test("postclaim failure is unknown") {
            let h = Harness([reply("{\"checked_in\":false}"),reply("{\"code\":0}"),reply("{}")])
            await h.engine.run("a", intent: .manual)
            expect(h.engine.record("a")?.checkedIn == nil, "claim ack insufficient")
        }
        await test("fresh query replaces an earlier true") {
            let h = Harness([reply("{\"checked_in\":true}"),reply("{}")])
            await h.engine.run("a", intent: .status)
            await h.engine.run("a", intent: .status)
            expect(h.engine.record("a")?.checkedIn == nil, "no local day cache")
        }
        await test("identity changes during status prevent claim/publication") {
            let h = Harness([reply("{\"checked_in\":false}")])
            h.hook = { _,_ in h.accounts["a"] = .init(id:"a", identity:"new", generation:UUID(), configuration:UUID()) }
            await h.engine.run("a", intent: .manual)
            expect(h.endpoints == ["a:status"] && h.engine.record("a") == nil, "old account revoked")
        }
        await test("disable during status prevents claim") {
            let h = Harness([reply("{\"checked_in\":false}")])
            h.hook = { _,_ in h.accounts.removeValue(forKey:"a") }
            await h.engine.run("a", intent: .manual)
            expect(h.endpoints == ["a:status"] && h.engine.record("a") == nil, "disabled")
        }
        await test("configuration cycle cannot publish old status") {
            let h = Harness([reply("{\"checked_in\":true}")])
            h.hook = { acc,_ in h.accounts["a"] = .init(id:acc.id, identity:acc.identity, generation:acc.generation, configuration:UUID()) }
            await h.engine.run("a", intent: .status)
            expect(h.engine.record("a") == nil, "revision revoked")
        }
        await test("account changes during claim prevent confirmation request") {
            let h = Harness([reply("{\"checked_in\":false}"),reply("{\"code\":0}")])
            h.hook = { _,endpoint in if endpoint == .claim { h.accounts.removeValue(forKey:"a") } }
            await h.engine.run("a", intent: .manual)
            expect(h.endpoints == ["a:status","a:claim"] && h.engine.record("a") == nil, "claim result revoked")
        }
        await test("same account concurrent clicks singleflight") {
            let h = Harness([reply("{\"checked_in\":true}")])
            h.hook = { _,_ in await h.engine.run("a", intent: .manual) }
            await h.engine.run("a", intent: .manual)
            expect(h.endpoints == ["a:status"], "no duplicate")
        }
        await test("different instance cannot receive another result") {
            let h = Harness([reply("{\"checked_in\":true}")])
            h.accounts["b"] = .init(id:"b",identity:"synthetic-b",generation:UUID(),configuration:UUID())
            await h.engine.run("a", intent: .manual)
            expect(h.engine.record("b") == nil && !h.engine.busy("b"), "isolated instances")
        }
        await test("reset during ignored cancellation cannot republish") {
            let h = Harness([reply("{\"checked_in\":true}")])
            h.hook = { _,_ in h.engine.reset("a") }
            await h.engine.run("a", intent: .manual)
            expect(h.engine.record("a") == nil && !h.engine.busy("a"), "reset wins")
        }
        await test("no retry loop after transport error") {
            let h = Harness([])
            await h.engine.run("a", intent: .manual)
            expect(h.endpoints == ["a:status"] && h.engine.record("a")?.error == .network, "bounded attempt")
        }
        await test("reconcile deletes records") {
            let h = Harness([reply("{\"checked_in\":true}")])
            await h.engine.run("a", intent: .status)
            h.engine.reconcile([])
            expect(h.engine.record("a") == nil, "deleted instance purged")
        }
        await test("gate synchronously revokes and cancels") {
            let gate = TraeCheckInCredentialGate()
            let stamp = gate.stamp("synthetic")
            var cancelled = false
            let flight = UUID()
            expect(gate.register(stamp,flight:flight,cancel:{ cancelled=true }), "registered")
            gate.mutate("synthetic") { }
            expect(cancelled && !gate.isCurrent(stamp), "immediate invalidation")
            var lateCancelled = false
            expect(!gate.register(stamp,flight:UUID(),cancel:{lateCancelled=true}) && lateCancelled, "old request cannot start")
        }
        await test("gate stale cleanup cannot unhook new flight") {
            let gate = TraeCheckInCredentialGate()
            let stamp = gate.stamp("synthetic")
            let first = UUID(), second = UUID()
            var cancelled = false
            gate.register(stamp,flight:first,cancel:{})
            gate.register(stamp,flight:second,cancel:{cancelled=true})
            gate.unregister(stamp,flight:first)
            gate.mutate("synthetic") { }
            expect(cancelled, "new flight retained")
            expect(gate.isCurrent(gate.stamp("other")), "other instance unaffected")
        }
        await test("production config disable-enable ABA rejects suspended false") {
            await configurationCycle(ConfigurationHarness.config(enabled: false))
        }
        await test("production config CN-international-CN ABA rejects suspended false") {
            await configurationCycle(ConfigurationHarness.config(provider: "traeInternational"))
        }
        await test("production config delete-restore ABA rejects suspended false") {
            await configurationCycle(nil)
        }
        await test("production config credential-type ABA rejects suspended false") {
            await configurationCycle(ConfigurationHarness.config(credential: "apiKey"))
        }
        await test("production config custom-endpoint ABA rejects suspended false") {
            await configurationCycle(ConfigurationHarness.config(customURL: "https://synthetic.invalid"))
        }
        await test("production config retype-restore ABA rejects suspended false") {
            await configurationCycle(ConfigurationHarness.config(provider: "openAI"))
        }
        await test("production config unchanged projection preserves epoch and observation") {
            let h = ConfigurationHarness()
            h.prepare("a")
            let old = h.currentAccount("a")!
            let stamp = h.credentials.stamp("a")
            let run = Task { await h.engine.run("a", intent: .status) }
            await h.waitForStatus()
            // Same projected fields models a label/model/group-only edit.
            h.configurations = [ConfigurationHarness.config(), ConfigurationHarness.config("b")]
            expect(h.currentAccount("a") == old && h.credentials.isCurrent(stamp), "unchanged epoch")
            expect(h.cancellations == 0, "unchanged flight survives")
            h.suspendedStatus!.resume(returning: reply("{\"checked_in\":true}"))
            h.suspendedStatus = nil
            await run.value
            expect(h.engine.record("a")?.checkedIn == true, "unrelated edit retains valid observation")
        }
        await test("production config revokes preparation snapshot before registration") {
            let h = ConfigurationHarness()
            let config = ConfigurationHarness.config()
            let epoch = h.configurationGate.generation(for: config)!
            let stamp = h.credentials.stamp("a")
            h.preparations["a"] = UUID()
            h.configurations = [ConfigurationHarness.config(enabled: false)]
            h.configurations = [config]
            expect(h.preparations["a"] == nil, "preparation cleared synchronously")
            expect(h.configurationGate.generation(for: config) != epoch, "suspended preparation epoch rejected")
            var cancelled = false
            expect(!h.credentials.register(stamp, flight: UUID(), cancel: { cancelled = true }) && cancelled,
                   "stale preparation cannot register a flight")
            expect(h.endpoints.isEmpty, "preparation sends nothing")
        }
        print("PASS \(cases) production Swift offline fixture groups")
    }
}
