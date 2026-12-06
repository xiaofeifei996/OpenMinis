import Foundation

private typealias Summary = TraeCreditSummary
private typealias Wire = TraeCheckInProtocol
private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
private enum FixtureError: Error { case failed(String) }
private func report(_ message: String) {
    // Bypass stdout/stdio buffering: CI pipes output through tee and a thrown
    // top-level error can trap before buffered PASS/case diagnostics are flushed.
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
private func expect(_ condition: Bool, _ message: String = "unexpected result",
                    file: StaticString = #fileID, line: UInt = #line) throws {
    if !condition { throw FixtureError.failed("\(file):\(line): \(message)") }
}
private func jsonReply(_ root: Any, status: Int = 200) throws -> Wire.Reply {
    Wire.Reply(status: status, data: try JSONSerialization.data(withJSONObject: root))
}
private func reply(_ packs: [Any], extras: [String: Any] = [:]) throws -> Wire.Reply {
    var root = extras
    root["code"] = 0
    root["user_entitlement_pack_list"] = packs
    return try jsonReply(root)
}
private func balances(trae: Any = 73, combined: Any = 173) -> [String: Any] {
    ["balance_summary": [["source": 1, "total_balance": trae]], "total_balance": combined]
}
private func pack(product: Int = 1, group: Int? = 0, endpoint: Int? = 0,
                  limit: Any? = 100, used: Any? = 20, hidden: Bool? = false,
                  start: Any? = nil, end: Any? = nil, expire: Any? = nil) -> [String: Any] {
    var quota: [String: Any] = [:]
    quota["credits_limit"] = limit
    var base: [String: Any] = ["product_type": product]
    base["available_endpoint"] = endpoint
    if product == 2 { base["product_extra"] = ["package_extra": ["quota": quota]] }
    else { base["product_extra"] = ["subscription_extra": ["quota": quota]] }
    base["start_time"] = start
    base["end_time"] = end
    var usage: [String: Any] = [:]
    usage["credits_amount"] = used
    var result: [String: Any] = ["entitlement_base_info": base, "usage": usage]
    result["group_type"] = group
    result["is_hide"] = hidden
    result["expire_time"] = expire
    return result
}
private func base(_ value: [String: Any], _ edit: (inout [String: Any]) -> Void) -> [String: Any] {
    var result = value
    var info = result["entitlement_base_info"] as? [String: Any] ?? [:]
    edit(&info)
    result["entitlement_base_info"] = info
    return result
}
private func usage(_ value: [String: Any], _ edit: (inout [String: Any]) -> Void) -> [String: Any] {
    var result = value
    var info = result["usage"] as? [String: Any] ?? [:]
    edit(&info)
    result["usage"] = info
    return result
}
private func parse(_ packs: [Any], extras: [String: Any] = [:]) throws -> Summary {
    try Summary.parse(reply(packs, extras: extras), now: fixedNow)
}
private func rejects(_ reply: Wire.Reply, _ failure: Wire.Failure) throws {
    do {
        _ = try Summary.parse(reply, now: fixedNow)
        throw FixtureError.failed("accepted invalid response")
    } catch let result as Wire.Failure { try expect(result == failure) }
}
@MainActor
private final class Harness {
    typealias Account = TraeCheckInEngine.Account
    var accounts: [String: Account] = [:]
    var calls: [String: Int] = [:]
    var respond: (Account) async throws -> Wire.Reply = { _ in try reply([pack()]) }
    lazy var engine = TraeCreditRefreshEngine(account: { [weak self] in self?.accounts[$0] },
        now: { fixedNow }, transport: { [unowned self] account in
            self.calls[account.id, default: 0] += 1
            return try await self.respond(account)
        })
    init() {
        accounts["a"] = Account(id: "a", identity: "synthetic-a", generation: UUID(), configuration: UUID())
        accounts["b"] = Account(id: "b", identity: "synthetic-b", generation: UUID(), configuration: UUID())
    }
}
@MainActor
private func waitUntil(_ predicate: () -> Bool) async throws {
    for _ in 0..<5_000 {
        if predicate() { return }
        await Task.yield()
    }
    throw FixtureError.failed("fixture continuation was not reached")
}

@main
struct TraeCreditFixtures {
    @MainActor
    static func main() async throws {
        var count = 0
        func test(_ name: String, _ body: @MainActor () async throws -> Void) async throws {
            report("RUN Swift credits: \(name)")
            do {
                try await body()
            } catch {
                report("FAIL Swift credits: \(name): \(error)")
                throw error
            }
            count += 1
            report("PASS Swift credits: \(name)")
        }
        try await test("official structure fixture drives real plan extra and endpoint presentation") {
            let file = URL(fileURLWithPath: CommandLine.arguments[1])
            let summary = try Summary.parse(Wire.Reply(status: 200, data: Data(contentsOf: file)), now: fixedNow)
            let general = summary.endpoints[.general]!
            let work = summary.endpoints[.work]!
            try expect(general.plan.used == 250 && general.plan.total == .finite(1000))
            try expect(general.extra.used == 40 && general.extra.total == .finite(300))
            try expect(general.remaining == .finite(1010) && work.remaining == .finite(125))
            // This asserts US grouping, not POSIX machine-number formatting.
            // Apple's en_US_POSIX decimal pattern is 0.###### (no grouping).
            let locale = Locale(identifier: "en_US")
            let planText = TraeCreditDisplay.usedTotal(general.plan, locale: locale)
            let extraText = TraeCreditDisplay.usedTotal(general.extra, locale: locale)
            try expect(planText == "250 / 1,000", "General plan used/total: \(planText)")
            try expect(extraText == "40 / 300", "General extra used/total: \(extraText)")
            report("SYNTHETIC, NOT ACCOUNT DATA: General plan \(planText); extra \(extraText); remaining \(TraeCreditDisplay.amount(general.remaining, locale: locale)); Work remaining \(TraeCreditDisplay.amount(work.remaining, locale: locale))")
        }
        try await test("direct TRAE source balance wins even with missing usage") {
            let value = try parse([pack(used: nil)], extras: balances())
            try expect(value.reportedTraeBalance == .finite(73) && value.traeRemainingBalance == .finite(73))
            try expect(value.endpoints[.general]?.plan.used == nil && value.endpoints[.general]?.remaining == nil)
            try expect(value.hasUnreportedValues)
        }
        try await test("unknown category product and scope never erase legal direct balances") {
            for p in [pack(group: 99), pack(product: 999, group: nil), pack(endpoint: 99)] {
                let value = try parse([p], extras: balances())
                try expect(value.traeRemainingBalance == .finite(73) && value.reportedCombinedBalance == .finite(173))
                try expect(value.endpoints[.general]?.remaining == nil)
            }
        }
        try await test("TRAE and combined balances stay distinct and never pollute endpoints") {
            let value = try parse([pack(), pack(endpoint: 1, limit: 40, used: 5)], extras: balances())
            try expect(value.reportedTraeBalance == .finite(73) && value.reportedCombinedBalance == .finite(173))
            try expect(value.traeRemainingBalance == .finite(73))
            try expect(value.endpoints[.general]?.remaining == .finite(80) && value.endpoints[.work]?.remaining == .finite(35))
            let packsOnly = try parse([pack()])
            try expect(packsOnly.reportedCombinedBalance == nil && packsOnly.traeRemainingBalance == .finite(80))
        }
        try await test("source two and combined total alone are never a TRAE balance") {
            let extras: [String: Any] = ["balance_summary": [["source": 2, "total_balance": 900]],
                                         "total_balance": 901, "credits": 999, "extra_credits": 888]
            let empty = try parse([], extras: extras)
            try expect(empty.reportedTraeBalance == nil && empty.traeRemainingBalance == nil)
            try expect(empty.reportedCombinedBalance == .finite(901) && empty.endpoints[.general]?.remaining == nil)
            try expect(parse([pack()], extras: extras).traeRemainingBalance == .finite(80))
        }
        try await test("first duplicate source wins without summing or skipping invalid first match") {
            for (index, first) in ([12, "12", NSNull(), false] as [Any]).enumerated() {
                let value = try parse([pack()], extras: ["balance_summary": [
                    ["source": 2, "total_balance": 999], ["source": 1, "total_balance": first],
                    ["source": 1, "total_balance": 50]]])
                let valid = index == 0
                try expect(value.reportedTraeBalance == (valid ? .finite(12) : nil))
                try expect(value.traeRemainingBalance == .finite(valid ? 12 : 80))
            }
            let missing = try parse([pack()], extras: ["balance_summary": [
                ["source": 1], ["source": 1, "total_balance": 50]]])
            try expect(missing.reportedTraeBalance == nil && missing.traeRemainingBalance == .finite(80))
        }
        try await test("source requires a nonboolean integer JSON number not a coerced enum") {
            for source in ["1", true, false, NSNull(), 1.5, -1, 2, [1]] as [Any] {
                let value = try parse([pack()], extras: ["balance_summary": [
                    ["source": source, "total_balance": 999], ["source": 1.0, "total_balance": 12]]])
                try expect(value.reportedTraeBalance == .finite(12))
            }
        }
        try await test("direct zero minus one fractional and large finite numbers are valid") {
            let cases: [(Double, Summary.Amount)] = [(0, .finite(0)), (-1, .unlimited),
                (12.25, .finite(12.25)), (1e308, .finite(1e308))]
            for (raw, expected) in cases {
                let value = try parse([], extras: balances(trae: raw, combined: raw))
                try expect(value.reportedTraeBalance == expected && value.reportedCombinedBalance == expected)
                try expect(value.traeRemainingBalance == expected && value.endpoints[.general]?.remaining == nil)
            }
        }
        try await test("direct strings Bool null other negatives and structures cannot become numbers") {
            for raw in ["12", "0", "-1", "1e309", "NaN", "Infinity", "", true, false,
                        NSNull(), -2, -0.5, [1], ["value": 1]] as [Any] {
                let value = try parse([pack()], extras: balances(trae: raw, combined: raw))
                try expect(value.reportedTraeBalance == nil && value.reportedCombinedBalance == nil)
                try expect(value.traeRemainingBalance == .finite(80))
            }
        }
        try await test("malformed balance summary is ignorable for strict pack fallback") {
            for raw in [NSNull(), "broken", true, 1, ["source": 1], [1, NSNull(), "row"]] as [Any] {
                let value = try parse([pack()], extras: ["balance_summary": raw, "total_balance": 19])
                try expect(value.reportedTraeBalance == nil && value.traeRemainingBalance == .finite(80))
                try expect(value.reportedCombinedBalance == .finite(19))
            }
        }
        try await test("direct balance without absent or null packlist keeps details unknown") {
            for direct in [balances(), ["total_balance": 0],
                           ["balance_summary": [["source": 1, "total_balance": -1]]]] as [[String: Any]] {
                for nullList in [false, true] {
                    var root = direct
                    if nullList { root["user_entitlement_pack_list"] = NSNull() }
                    let value = try Summary.parse(jsonReply(root), now: fixedNow)
                    try expect(value.orderedEndpoints == [.general] && value.endpoints[.general]?.plan == .unknown)
                    try expect(value.endpoints[.general]?.extra == .unknown && value.endpoints[.general]?.remaining == nil)
                    try expect(value.hasUnreportedValues)
                    if direct["balance_summary"] == nil { try expect(value.traeRemainingBalance == nil) }
                }
            }
        }
        try await test("missing packlist without any legal direct balance remains invalid") {
            for extras in [[:], balances(trae: "1", combined: true),
                           ["balance_summary": [["source": 2, "total_balance": 99]]],
                           ["balance_summary": [["source": 1, "total_balance": -2]]]] as [[String: Any]] {
                for nullList in [false, true] {
                    var root = extras
                    if nullList { root["user_entitlement_pack_list"] = NSNull() }
                    try rejects(jsonReply(root), .invalidResponse)
                }
            }
        }
        try await test("explicit malformed packlist is rejected even with both legal direct balances") {
            for raw in [true, 1, "[]", ["pack": 1]] as [Any] {
                var root = balances()
                root["user_entitlement_pack_list"] = raw
                try rejects(jsonReply(root), .invalidResponse)
            }
        }
        try await test("raw and nested direct balance envelopes produce identical summaries") {
            for hasPacks in [false, true] {
                var root = balances()
                if hasPacks { root["user_entitlement_pack_list"] = [pack()] }
                let direct = try Summary.parse(jsonReply(root), now: fixedNow)
                let nested = try Summary.parse(jsonReply(["code": 0, "data": root]), now: fixedNow)
                try expect(direct == nested && direct.traeRemainingBalance == .finite(73))
            }
        }
        try await test("root data conflicts reject pack and balance fields including null") {
            for key in ["user_entitlement_pack_list", "balance_summary", "total_balance"] {
                for raw in [NSNull(), [], 0] as [Any] {
                    var root: [String: Any] = ["code": 0, "data": balances()]
                    root[key] = raw
                    try rejects(jsonReply(root), .invalidResponse)
                }
            }
        }
        try await test("legal direct balances cannot bypass HTTP code or malformed envelope boundaries") {
            let direct = balances()
            for status in [401, 403] { try rejects(jsonReply(direct, status: status), .authentication) }
            try rejects(jsonReply(direct, status: 503), .server)
            for code in [true, "0", 0.5] as [Any] {
                var root = direct
                root["code"] = code
                try rejects(jsonReply(root), .invalidResponse)
                try rejects(jsonReply(["code": 0, "data": root]), .invalidResponse)
            }
            for code in [1001, 7] {
                var root = direct
                root["code"] = code
                try rejects(jsonReply(root), code == 1001 ? .authentication : .server)
                try rejects(jsonReply(["code": 0, "data": root]), code == 1001 ? .authentication : .server)
            }
            for data in [NSNull(), [], "invalid"] as [Any] {
                var root = direct
                root["data"] = data
                try rejects(jsonReply(root), .invalidResponse)
            }
        }
        try await test("direct overflow is never finite balance or unlimited sentinel") {
            // A JSON parser may reject 1e309 before ns-style validation; either
            // boundary must prevent publishing it as a direct balance.
            let raw = Data("{\"user_entitlement_pack_list\":[],\"balance_summary\":[{\"source\":1,\"total_balance\":1e309}],\"total_balance\":1e309}".utf8)
            do {
                let value = try Summary.parse(Wire.Reply(status: 200, data: raw), now: fixedNow)
                try expect(value.reportedTraeBalance == nil && value.reportedCombinedBalance == nil)
                try expect(value.traeRemainingBalance == nil)
            } catch let failure as Wire.Failure { try expect(failure == .invalidResponse) }
        }
        try await test("absent direct balance strictly aggregates General and Work remaining") {
            let value = try parse([pack(), pack(endpoint: 1, limit: 40, used: 5)])
            try expect(value.reportedTraeBalance == nil && value.reportedCombinedBalance == nil)
            try expect(value.traeRemainingBalance == .finite(115))
            let statusOnly = try parse([], extras: ["credits": 999, "extra_credits": 888])
            try expect(statusOnly.traeRemainingBalance == nil && statusOnly.reportedCombinedBalance == nil)
        }
        try await test("strict endpoint fallback preserves unknown in either General or Work") {
            for unknown in [0, 1] {
                let value = try parse([pack(used: unknown == 0 ? nil : 20),
                                      pack(endpoint: 1, used: unknown == 1 ? nil : 20)])
                try expect(value.traeRemainingBalance == nil)
            }
            let unlimitedAndUnknown = try parse([pack(limit: -1), pack(endpoint: 1, used: nil)])
            try expect(unlimitedAndUnknown.traeRemainingBalance == nil)
        }
        try await test("strict endpoint fallback rejects overflow and empty but preserves known unlimited") {
            let across = try parse([pack(limit: "1e308", used: 0), pack(endpoint: 1, limit: "1e308", used: 0)])
            try expect(across.endpoints[.general]?.remaining == .finite(1e308))
            try expect(across.endpoints[.work]?.remaining == .finite(1e308) && across.traeRemainingBalance == nil)
            let within = try parse([pack(limit: "1e308", used: 0), pack(limit: "1e308", used: 0)])
            try expect(within.traeRemainingBalance == nil && within.endpoints[.general]?.remaining == nil)
            let unlimited = try parse([pack(limit: -1), pack(endpoint: 1)])
            try expect(unlimited.traeRemainingBalance == .unlimited)
            try expect(parse([]).traeRemainingBalance == nil)
            let empty = Summary(endpoints: [:])
            try expect(empty.reportedTraeBalance == nil && empty.reportedCombinedBalance == nil && empty.traeRemainingBalance == nil)
        }
        try await test("all six official plan product enums without group") {
            for product in [0, 1, 4, 6, 8, 100] {
                let value = try parse([pack(product: product, group: nil)]).endpoints[.general]!
                try expect(value.plan.used == 20 && value.plan.total == .finite(100))
                try expect(value.extra == .unknown)
            }
        }
        try await test("all five official extra product enums without group") {
            for product in [2, 3, 5, 7, 9] {
                let value = try parse([pack(product: product, group: nil)]).endpoints[.general]!
                try expect(value.extra.used == 20 && value.extra.total == .finite(100))
            }
        }
        try await test("all six group enums override legacy product classification") {
            for group in 0...5 {
                let value = try parse([pack(product: group == 0 ? 2 : 1, group: group)]).endpoints[.general]!
                try expect((group == 0 ? value.plan : value.extra).total == .finite(100))
            }
        }
        try await test("unknown group never falls back to convenient product") {
            let value = try parse([pack(), pack(group: 99)]).endpoints[.general]!
            try expect(value.plan == .unknown && value.extra == .unknown && value.remaining == nil)
        }
        try await test("unknown product and absent group do not silently disappear") {
            let value = try parse([pack(), pack(product: 999, group: nil)]).endpoints[.general]!
            try expect(value.plan == .unknown && value.remaining == nil)
        }
        try await test("subscription nested quota wins over base quota") {
            let p = base(pack()) { $0["quota"] = ["credits_limit": 999] }
            try expect(parse([p]).endpoints[.general]?.plan.total == .finite(100))
        }
        try await test("nonpackage fallback quota is supported") {
            let p = base(pack(product: 3, group: nil)) {
                $0["product_extra"] = nil
                $0["quota"] = ["credits_limit": "45.5"]
            }
            try expect(parse([p]).endpoints[.general]?.extra.remaining == .finite(25.5))
        }
        try await test("package never falls back to unrelated base quota") {
            let p = base(pack(product: 2, group: nil)) {
                $0["product_extra"] = nil
                $0["quota"] = ["credits_limit": 999]
            }
            try expect(parse([p]).endpoints[.general]?.extra.total == nil)
        }
        try await test("numeric credit strings keep scale one and fractional precision") {
            let value = try parse([pack(limit: "100.25", used: "0.5")]).endpoints[.general]!
            try expect(value.plan.total == .finite(100.25) && value.remaining == .finite(99.75))
        }
        try await test("missing usage is not inferred as zero") {
            let value = try parse([pack(used: nil)]).endpoints[.general]!
            try expect(value.plan.used == nil && value.plan.total == .finite(100) && value.remaining == nil)
        }
        try await test("missing limit is not inferred as zero") {
            let value = try parse([pack(limit: nil)]).endpoints[.general]!
            try expect(value.plan.used == 20 && value.plan.total == nil && value.remaining == nil)
        }
        try await test("partial invalid same bucket propagates unknown instead of undercounting") {
            let value = try parse([pack(), pack(used: nil)]).endpoints[.general]!
            try expect(value.plan.used == nil && value.plan.total == .finite(200) && value.remaining == nil)
        }
        try await test("empty list and absent category remain unknown not fabricated zero") {
            let empty = try parse([]).endpoints[.general]!
            try expect(empty.plan == .unknown && empty.extra == .unknown && empty.remaining == nil)
            try expect(parse([pack()]).endpoints[.general]?.extra == .unknown)
        }
        try await test("explicit zero is a valid reported value") {
            let value = try parse([pack(limit: 0, used: 0)]).endpoints[.general]!
            try expect(value.plan.used == 0 && value.plan.total == .finite(0) && value.remaining == .finite(0))
        }
        try await test("booleans null empty NaN infinity and negative amounts are not numbers") {
            for raw in [true, NSNull(), "", " ", "NaN", "Infinity", -2] as [Any] {
                let value = try parse([pack(limit: raw, used: raw)]).endpoints[.general]!
                try expect(value.plan.total == nil && value.plan.used == nil && value.remaining == nil)
            }
        }
        try await test("minus one means unlimited only for total and remaining") {
            let value = try parse([pack(limit: -1, used: "4.5")]).endpoints[.general]!
            try expect(value.plan.used == 4.5 && value.plan.total == .unlimited && value.remaining == .unlimited)
            let absent = try parse([pack(limit: -1, used: nil)]).endpoints[.general]!
            try expect(absent.plan.used == nil && absent.remaining == .unlimited)
        }
        try await test("overused packs clamp separately before summing remaining") {
            let value = try parse([pack(limit: 10, used: 20), pack(limit: 10, used: 0)]).endpoints[.general]!
            try expect(value.plan.used == 20 && value.plan.total == .finite(20) && value.remaining == .finite(10))
        }
        try await test("hidden malformed and hidden unknown product packs are ignored") {
            var hidden: [String: Any] = ["is_hide": true]
            hidden["entitlement_base_info"] = ["product_type": 999]
            let value = try parse([pack(), hidden]).endpoints[.general]!
            try expect(value.plan.total == .finite(100) && value.remaining == .finite(80))
        }
        try await test("malformed hide flag cannot invent a usable pack") {
            var p = pack()
            p["is_hide"] = "false"
            try expect(parse([pack(), p]).endpoints[.general]?.remaining == nil)
        }
        try await test("expired seconds milliseconds and microseconds excluded") {
            for end in [1_799_999_999, "1799999999000", "1799999999000000"] as [Any] {
                let value = try parse([pack(), pack(end: end)]).endpoints[.general]!
                try expect(value.plan.total == .finite(100) && value.remaining == .finite(80))
            }
        }
        try await test("end time boundary and fallback expire time excluded") {
            for p in [pack(end: 1_800_000_000), pack(expire: 1_799_999_999), pack(end: 0, expire: 1_799_999_999)] {
                try expect(parse([pack(), p]).endpoints[.general]?.plan.total == .finite(100))
            }
        }
        try await test("end and expire independently exclude packs at the earliest boundary") {
            for candidate in [
                pack(end: 1_800_001_000, expire: 1_799_999_999),
                pack(end: 1_799_999_999, expire: 1_800_001_000),
                pack(end: 1_800_001_000, expire: 1_800_000_000),
                pack(end: 1_800_000_000, expire: 1_800_001_000)
            ] {
                let value = try parse([pack(), candidate])
                try expect(value.endpoints[.general]?.plan.total == .finite(100)
                    && value.endpoints[.general]?.remaining == .finite(80),
                    "an expired pack remained usable because its other boundary was future")
                try expect(parse([candidate]).traeRemainingBalance == nil,
                           "an independently expired pack supplied a fallback balance")
            }
            for candidate in [
                pack(end: 1_800_001_000, expire: 1_800_000_500),
                pack(end: 1_800_000_500, expire: 1_800_001_000)
            ] {
                let value = try parse([candidate])
                try expect(value.traeRemainingBalance == .finite(80)
                    && value.balanceValidBefore == fixedNow.addingTimeInterval(500),
                    "future pack fallback did not use the earliest end or expire boundary")
            }
        }
        try await test("not yet started packs excluded and invalid dates unknown") {
            try expect(parse([pack(), pack(start: 1_800_001_000)]).endpoints[.general]?.plan.total == .finite(100))
            try expect(parse([pack(end: "broken")]).endpoints[.general]?.plan.total == nil)
        }
        try await test("actual current-list helper supplies no status callback so distinct enums not guessed") {
            for status in [0, 1, 5] {
                var p = pack()
                p["status"] = status
                try expect(parse([p]).endpoints[.general]?.remaining == .finite(80))
            }
        }
        try await test("general and work never merge into a misleading scalar") {
            let value = try parse([pack(limit: 100), pack(endpoint: 1, limit: 40, used: 5)])
            try expect(value.orderedEndpoints == [.general, .work])
            try expect(value.endpoints[.general]?.remaining == .finite(80))
            try expect(value.endpoints[.work]?.remaining == .finite(35))
        }
        try await test("missing endpoint uses official general default but unknown endpoint poisons totals") {
            try expect(parse([pack(endpoint: nil)]).endpoints[.general]?.remaining == .finite(80))
            try expect(parse([pack(), pack(endpoint: 9)]).endpoints[.general]?.remaining == nil)
        }
        try await test("legacy request counts and dollar fields never masquerade as credits") {
            let p = base(usage(pack(limit: nil, used: nil)) {
                $0["basic_usage_amount"] = 5
                $0["premium_model_fast_amount"] = 10
            }) { $0["quota"] = ["basic_usage_limit": 20, "premium_model_fast_request_limit": 100] }
            let value = try parse([pack(), p], extras: ["is_dollar_usage_billing": true]).endpoints[.general]!
            try expect(value.plan.total == nil && value.plan.used == nil && value.remaining == nil)
        }
        try await test("Doubao original units and root balances excluded from entitlement aggregation") {
            let value = try parse([pack()], extras: ["total_balance": 999999, "credits": 888888,
                "extra_credits": 777777, "doubao_credits_per_trae_credit": 100,
                "balance_summary": [["source": "doubao", "total_balance": 9000000]]]).endpoints[.general]!
            try expect(value.plan.total == .finite(100) && value.remaining == .finite(80))
        }
        try await test("server converted CN credits are already in credits with no extra multiplier") {
            let p = usage(pack(limit: 10, used: 2)) { $0["is_cn_credits_converted"] = true }
            try expect(parse([pack(), p]).endpoints[.general]?.remaining == .finite(88))
        }
        try await test("malformed conversion metadata cannot be assumed comparable") {
            let p = usage(pack()) { $0["is_cn_credits_converted"] = "true" }
            try expect(parse([pack(), p]).endpoints[.general]?.remaining == nil)
        }
        try await test("direct and nested data envelopes both parse") {
            let direct = try parse([pack()])
            let nested = try Summary.parse(jsonReply(["code": 0, "data": ["user_entitlement_pack_list": [pack()]]]), now: fixedNow)
            try expect(direct == nested)
        }
        try await test("conflicting and malformed envelopes fail closed") {
            let roots: [[String: Any]] = [["code": 0, "data": []], ["code": 0, "data": NSNull()],
                ["user_entitlement_pack_list": [], "data": ["user_entitlement_pack_list": [pack()]]], [:]]
            for root in roots {
                try rejects(jsonReply(root), .invalidResponse)
            }
        }
        try await test("HTTP auth server and API business failures remain fixed categories") {
            for status in [401, 403] { try rejects(jsonReply([:], status: status), .authentication) }
            try rejects(jsonReply([:], status: 503), .server)
            try rejects(jsonReply(["code": 1001]), .authentication)
            try rejects(jsonReply(["code": 9095]), .server)
            try rejects(jsonReply(["code": 0, "data": ["code": 7]]), .server)
        }
        try await test("boolean string and fractional codes are invalid rather than zero") {
            for code in [false, "0", 0.5] as [Any] {
                try rejects(jsonReply(["code": code, "user_entitlement_pack_list": []]), .invalidResponse)
            }
        }
        try await test("oversized invalid JSON and nonpack entries cannot become balances") {
            try rejects(Wire.Reply(status: 200, data: Data(repeating: 32, count: 1_048_577)), .invalidResponse)
            try rejects(Wire.Reply(status: 200, data: Data("not json".utf8)), .invalidResponse)
            try expect(parse([pack(), 1]).endpoints[.general]?.remaining == nil)
        }
        try await test("aggregate overflow is unknown and never infinity sentinel") {
            let value = try parse([pack(limit: "1e308", used: "1e308"), pack(limit: "1e308", used: "1e308")])
            try expect(value.endpoints[.general]?.plan.total == nil && value.endpoints[.general]?.plan.used == nil)
        }
        try await test("production formatter shows used total not remaining total with two decimals") {
            let locale = Locale(identifier: "en_US_POSIX")
            let value = try parse([pack(limit: "100.25", used: "3.125")]).endpoints[.general]!
            try expect(TraeCreditDisplay.usedTotal(value.plan, locale: locale) == "3.12 / 100.25"
                || TraeCreditDisplay.usedTotal(value.plan, locale: locale) == "3.13 / 100.25")
            try expect(TraeCreditDisplay.usedTotal(nil, locale: locale) == "— / —")
            try expect(TraeCreditDisplay.amount(.unlimited, locale: locale) == "∞")
        }
        try await test("independent request uses official POST full data and usage body") {
            let credential = Wire.Credential(token: "synthetic-not-real", deviceID: "synthetic-device",
                site: "china", gate: "https://api.trae.cn", apiOrigin: "https://trae-api-cn.mchost.guru")
            let request = try TraeCreditProtocol.request(credential: credential)
            try expect(request.url?.absoluteString == "https://api.trae.cn/trae/api/v2/pay/user_current_entitlement_list")
            try expect(request.httpMethod == "POST" && !request.httpShouldHandleCookies)
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Bool]
            try expect(body == ["require_usage": true, "full_data": true])
            try expect(request.value(forHTTPHeaderField: "Authorization") == "Cloud-IDE-JWT synthetic-not-real")
        }
        try await test("request refuses international custom host missing device and header injection") {
            let credentials = [
                Wire.Credential(token: "synthetic", deviceID: "d", site: "international", gate: "https://api.trae.cn", apiOrigin: "https://trae-api-cn.mchost.guru"),
                Wire.Credential(token: "synthetic", deviceID: "d", site: "china", gate: "https://example.invalid", apiOrigin: "https://trae-api-cn.mchost.guru"),
                Wire.Credential(token: "synthetic", deviceID: "", site: "china", gate: "https://api.trae.cn", apiOrigin: "https://trae-api-cn.mchost.guru"),
                Wire.Credential(token: "bad\r\nheader", deviceID: "d", site: "china", gate: "https://api.trae.cn", apiOrigin: "https://trae-api-cn.mchost.guru")]
            for credential in credentials {
                do {
                    _ = try TraeCreditProtocol.request(credential: credential)
                    throw FixtureError.failed("unsupported credential accepted")
                } catch let error as Wire.Failure { try expect(error == .unsupportedAccount) }
            }
        }
        try await test("engine refresh publishes actual parsed snapshot") {
            let h = Harness()
            await h.engine.refresh("a")
            try expect(h.calls["a"] == 1 && !h.engine.busy("a"))
            try expect(h.engine.record("a")?.summary?.endpoints[.general]?.remaining == .finite(80))
        }
        try await test("failed refresh clears previous balance and exposes only fixed failure") {
            let h = Harness()
            h.respond = { _ in try reply([pack()], extras: balances()) }
            await h.engine.refresh("a")
            try expect(h.engine.record("a")?.summary?.reportedTraeBalance == .finite(73))
            try expect(h.engine.record("a")?.summary?.reportedCombinedBalance == .finite(173))
            h.respond = { _ in throw URLError(.timedOut) }
            await h.engine.refresh("a")
            try expect(h.engine.record("a")?.summary == nil && h.engine.record("a")?.error == .timeout)
        }
        try await test("malformed entitlement does not invent zero balance") {
            let h = Harness()
            h.respond = { _ in try jsonReply(["code": 0]) }
            await h.engine.refresh("a")
            try expect(h.engine.record("a")?.error == .invalidResponse && h.engine.record("a")?.summary == nil)
        }
        try await test("per account singleflight prevents duplicate entitlement requests") {
            let h = Harness()
            var continuation: CheckedContinuation<Wire.Reply, Never>?
            h.respond = { _ in await withCheckedContinuation { continuation = $0 } }
            let first = Task { @MainActor in await h.engine.refresh("a") }
            try await waitUntil { continuation != nil }
            await h.engine.refresh("a")
            try expect(h.calls["a"] == 1 && h.engine.busy("a"))
            continuation!.resume(returning: try reply([pack()]))
            await first.value
            try expect(!h.engine.busy("a"))
        }
        try await test("stale cross-account reply cannot overwrite replacement snapshot") {
            let h = Harness()
            var continuation: CheckedContinuation<Wire.Reply, Never>?
            h.respond = { _ in await withCheckedContinuation { continuation = $0 } }
            let first = Task { @MainActor in await h.engine.refresh("a") }
            try await waitUntil { continuation != nil }
            h.accounts["a"] = Harness.Account(id: "a", identity: "new-synthetic-account", generation: UUID(), configuration: UUID())
            h.engine.reset("a")
            h.respond = { _ in try reply([pack(limit: 500, used: 10)], extras: balances(trae: 47, combined: 57)) }
            await h.engine.refresh("a")
            continuation!.resume(returning: try reply([pack(limit: 99999)], extras: balances(trae: 9999, combined: 19999)))
            await first.value
            try expect(h.engine.record("a")?.summary?.endpoints[.general]?.remaining == .finite(490))
            try expect(h.engine.record("a")?.summary?.reportedTraeBalance == .finite(47))
            try expect(h.engine.record("a")?.summary?.reportedCombinedBalance == .finite(57))
        }
        try await test("credential epoch ABA invalidates identical identity late response") {
            let h = Harness()
            let old = h.accounts["a"]!
            var continuation: CheckedContinuation<Wire.Reply, Never>?
            h.respond = { _ in await withCheckedContinuation { continuation = $0 } }
            let first = Task { @MainActor in await h.engine.refresh("a") }
            try await waitUntil { continuation != nil }
            h.accounts["a"] = Harness.Account(id: old.id, identity: old.identity, generation: UUID(), configuration: old.configuration)
            continuation!.resume(returning: try reply([pack()]))
            await first.value
            try expect(h.engine.record("a") == nil)
        }
        try await test("configuration epoch change rejects uncooperative transport reply") {
            let h = Harness()
            let old = h.accounts["a"]!
            var continuation: CheckedContinuation<Wire.Reply, Never>?
            h.respond = { _ in await withCheckedContinuation { continuation = $0 } }
            let first = Task { @MainActor in await h.engine.refresh("a") }
            try await waitUntil { continuation != nil }
            h.accounts["a"] = Harness.Account(id: old.id, identity: old.identity, generation: old.generation, configuration: UUID())
            continuation!.resume(returning: try reply([pack()]))
            await first.value
            try expect(h.engine.record("a") == nil)
        }
        try await test("detail exit and background reset discard late replies") {
            let h = Harness()
            var continuation: CheckedContinuation<Wire.Reply, Never>?
            h.respond = { _ in await withCheckedContinuation { continuation = $0 } }
            let first = Task { @MainActor in await h.engine.refresh("a") }
            try await waitUntil { continuation != nil }
            h.engine.resetAll()
            h.accounts["a"] = nil
            continuation!.resume(returning: try reply([pack()]))
            await first.value
            try expect(h.engine.record("a") == nil && !h.engine.busy("a"))
        }
        try await test("parent cancellation never publishes suspended successful reply") {
            let h = Harness()
            var continuation: CheckedContinuation<Wire.Reply, Never>?
            h.respond = { _ in await withCheckedContinuation { continuation = $0 } }
            let first = Task { @MainActor in await h.engine.refresh("a") }
            try await waitUntil { continuation != nil }
            first.cancel()
            continuation!.resume(returning: try reply([pack()]))
            await first.value
            try expect(h.engine.record("a") == nil && !h.engine.busy("a"))
        }
        try await test("unrelated account snapshot survives another account reset") {
            let h = Harness()
            await h.engine.refresh("a")
            await h.engine.refresh("b")
            h.engine.reset("a")
            try expect(h.engine.record("a") == nil && h.engine.record("b")?.summary != nil)
        }
        try await test("preexisting account observations hide synchronously on epoch change") {
            let h = Harness()
            h.respond = { _ in try reply([pack()], extras: balances()) }
            await h.engine.refresh("a")
            try expect(h.engine.record("a")?.summary?.reportedTraeBalance == .finite(73))
            try expect(h.engine.record("a")?.summary?.reportedCombinedBalance == .finite(173))
            let old = h.accounts["a"]!
            h.accounts["a"] = Harness.Account(id: old.id, identity: old.identity, generation: UUID(), configuration: old.configuration)
            try expect(h.engine.record("a") == nil)
        }
        try await test("post-claim refresh replaces an earlier entitlement observation") {
            let h = Harness()
            await h.engine.refresh("a")
            var statusCalls = 0
            var claims = 0
            let checkIn = TraeCheckInEngine(account: { h.accounts[$0] }, transport: { _, endpoint in
                if endpoint == .claim {
                    claims += 1
                    return try jsonReply(["code": 0])
                }
                statusCalls += 1
                return try jsonReply(["checked_in": statusCalls > 1])
            })
            await checkIn.run("a", intent: .manual)
            try expect(claims == 1 && statusCalls == 2 && checkIn.record("a")?.checkedIn == true)
            h.respond = { _ in try reply([pack(limit: 130, used: 20)]) }
            await h.engine.refresh("a")
            try expect(h.calls["a"] == 2)
            try expect(h.engine.record("a")?.summary?.endpoints[.general]?.remaining == .finite(110))
        }
        try await test("same-account reset replacement rejects the older successful credit flight") {
            let h = Harness()
            var continuation: CheckedContinuation<Wire.Reply, Never>?
            h.respond = { _ in await withCheckedContinuation { continuation = $0 } }
            let first = Task { @MainActor in await h.engine.refresh("a") }
            try await waitUntil { continuation != nil }
            h.engine.reset("a")
            h.respond = { _ in try reply([pack(limit: 150, used: 10)]) }
            await h.engine.refresh("a")
            continuation!.resume(returning: try reply([pack(limit: 99999)]))
            await first.value
            try expect(!h.engine.busy("a"))
            try expect(h.engine.record("a")?.summary?.endpoints[.general]?.remaining == .finite(140))
        }
        try await test("parallel different-account refresh remains independent of suspended flight") {
            let h = Harness()
            var continuation: CheckedContinuation<Wire.Reply, Never>?
            h.respond = { account in
                if account.id == "a" { return await withCheckedContinuation { continuation = $0 } }
                return try reply([pack(limit: 45, used: 5)])
            }
            let first = Task { @MainActor in await h.engine.refresh("a") }
            try await waitUntil { continuation != nil }
            await h.engine.refresh("b")
            try expect(h.engine.busy("a") && !h.engine.busy("b"))
            try expect(h.engine.record("b")?.summary?.endpoints[.general]?.remaining == .finite(40))
            continuation!.resume(returning: try reply([pack()]))
            await first.value
            try expect(h.calls["a"] == 1 && h.calls["b"] == 1)
        }
        try await test("missing account cannot start a request") {
            let h = Harness()
            h.accounts["a"] = nil
            await h.engine.refresh("a")
            try expect(h.calls["a"] == nil && h.engine.record("a") == nil)
        }
        report("PASS \(count) production Swift credit fixture groups (offline; no vendor requests)")
    }
}
