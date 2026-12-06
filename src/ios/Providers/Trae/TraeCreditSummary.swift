import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Official downloaded JS evidence and byte offsets: docs/trae-credits-20261205.md.
/// page.718f741b13.js:320572 selects the first source=1 (Trae) balance;
/// :265096 validates direct balances as finite JSON numbers >= 0 or -1.
/// Pack quota.credits_limit / usage.credits_amount stay at scale 1.
/// Never mix request counts, dollar usage, Doubao original units, or check-in rewards.
struct TraeCreditSummary: Equatable, Sendable {
    enum Endpoint: Int, CaseIterable, Hashable, Sendable { case general = 0, work = 1 }
    enum Category: Equatable, Sendable { case plan, extra }
    enum Amount: Equatable, Sendable {
        case finite(Double)
        case unlimited
    }
    struct Metrics: Equatable, Sendable {
        var used: Double?
        var total: Amount?
        var remaining: Amount?
        static let unknown = Metrics()
    }
    struct EndpointSummary: Equatable, Sendable {
        var plan: Metrics
        var extra: Metrics
        var remaining: Amount?
    }
    let endpoints: [Endpoint: EndpointSummary]
    let reportedTraeBalance: Amount?
    /// May include Doubao; never assign this to a TRAE endpoint or fallback to status credits.
    let reportedCombinedBalance: Amount?
    /// Earliest pack start/end/expiry that can change a derived balance. Direct
    /// source=1 balances are independent of pack details and have no such boundary.
    let fallbackValidBefore: Date?
    var balanceValidBefore: Date? { reportedTraeBalance == nil ? fallbackValidBefore : nil }

    init(endpoints: [Endpoint: EndpointSummary], reportedTraeBalance: Amount? = nil,
         reportedCombinedBalance: Amount? = nil, fallbackValidBefore: Date? = nil) {
        self.endpoints = endpoints
        self.reportedTraeBalance = reportedTraeBalance
        self.reportedCombinedBalance = reportedCombinedBalance
        self.fallbackValidBefore = fallbackValidBefore
    }

    /// Only complete endpoint balances can supply the pure-TRAE fallback.
    var traeRemainingBalance: Amount? {
        reportedTraeBalance ?? Self.sum(endpoints.values.map(\.remaining))
    }
    var orderedEndpoints: [Endpoint] { Endpoint.allCases.filter { endpoints[$0] != nil } }
    var hasUnreportedValues: Bool {
        endpoints.values.contains {
            $0.plan.used == nil || $0.plan.total == nil || $0.extra.used == nil
                || $0.extra.total == nil || $0.remaining == nil
        }
    }

    /// Absence is unknown, not zero. These are product types only; no
    /// subscription or unused status enum is assumed to describe pack.status.
    private static let planProducts: Set<Int> = [0, 1, 4, 6, 8, 100]
    private static let extraProducts: Set<Int> = [2, 3, 5, 7, 9]
    private struct Pack {
        let endpoint: Endpoint
        let category: Category?
        let metrics: Metrics
    }

    static func parse(_ reply: TraeCheckInProtocol.Reply, now: Date = Date()) throws -> Self {
        typealias Failure = TraeCheckInProtocol.Failure
        if reply.status == 401 || reply.status == 403 { throw Failure.authentication }
        guard reply.status == 200 else { throw Failure.server }
        guard reply.data.count <= 1_048_576,
              let root = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any]
        else { throw Failure.invalidResponse }
        let body: [String: Any]
        if let data = root["data"] {
            guard let nested = data as? [String: Any],
                  ["user_entitlement_pack_list", "balance_summary", "total_balance"].allSatisfy({ root[$0] == nil }) else {
                throw Failure.invalidResponse
            }
            body = nested
        } else { body = root }
        for object in [root, body] where object["code"] != nil {
            guard let code = integer(object["code"]) else { throw Failure.invalidResponse }
            if code == 1001 { throw Failure.authentication }
            guard code == 0 else { throw Failure.server }
        }
        let reportedTraeBalance = traeBalance(body["balance_summary"])
        let reportedCombinedBalance = directAmount(body["total_balance"])
        let rawPacks: [Any]
        if let value = body["user_entitlement_pack_list"], !(value is NSNull) {
            guard let list = value as? [Any] else { throw Failure.invalidResponse }
            rawPacks = list
        } else {
            // A direct balance can be valid without pack details, but cannot
            // excuse an explicitly malformed list. Empty details remain unknown.
            guard reportedTraeBalance != nil || reportedCombinedBalance != nil else {
                throw Failure.invalidResponse
            }
            rawPacks = []
        }
        var packs: [Pack] = []
        var fallbackValidBefore: Date?
        var unknownScope = false
        for raw in rawPacks {
            guard let pack = raw as? [String: Any] else { unknownScope = true; continue }
            // The official current-list visibility helper filters is_hide only.
            // Additionally exclude explicit expired/future packs; absent status
            // is permitted by that current-list contract, never coerced to 0.
            if boolean(pack["is_hide"]) == true { continue }
            guard pack["is_hide"] == nil || boolean(pack["is_hide"]) != nil else {
                unknownScope = true; continue
            }
            guard let base = pack["entitlement_base_info"] as? [String: Any] else {
                unknownScope = true; continue
            }
            // tJ/jR is called WITHOUT isActiveStatus in the actual page.
            // Do not conflate the distinct Active=0 and Active=1 enums.
            var valid = true
            // Include excluded future packs: their activation also invalidates
            // the current fallback. Treat end and expire independently so the
            // earliest known boundary wins, even when both fields are supplied.
            for value in [base["start_time"], base["end_time"], pack["expire_time"]] {
                if let time = timestamp(value), time > now.timeIntervalSince1970 {
                    let date = Date(timeIntervalSince1970: time)
                    fallbackValidBefore = fallbackValidBefore.map { min($0, date) } ?? date
                }
            }
            if let start = timestamp(base["start_time"]), start > now.timeIntervalSince1970 { continue }
            if [timestamp(base["end_time"]), timestamp(pack["expire_time"])].compactMap({ $0 })
                .contains(where: { $0 <= now.timeIntervalSince1970 }) { continue }
            for value in [base["start_time"], base["end_time"], pack["expire_time"]] {
                if let value, !(value is NSNull), number(value) == nil { valid = false }
            }
            let endpoint: Endpoint
            if base["available_endpoint"] == nil { endpoint = .general } // explicit official default
            else if let raw = integer(base["available_endpoint"]), let value = Endpoint(rawValue: raw) {
                endpoint = value
            } else { unknownScope = true; continue }
            let product = integer(base["product_type"])
            let category: Category?
            // New credits UI groups by group_type. Product types are the
            // fallback for older full-data responses without group_type.
            if pack["group_type"] != nil {
                switch integer(pack["group_type"]) {
                case 0: category = .plan
                case 1, 2, 3, 4, 5: category = .extra
                default: category = nil
                }
            } else if let product, planProducts.contains(product) { category = .plan }
            else if let product, extraProducts.contains(product) { category = .extra }
            else { category = nil }
            var metrics = Metrics.unknown
            if valid, let product {
                let extra = base["product_extra"] as? [String: Any]
                let quota: [String: Any]?
                if product == 2 { // Package has no base-quota fallback in the official helper.
                    quota = (extra?["package_extra"] as? [String: Any])?["quota"] as? [String: Any]
                } else {
                    quota = (extra?["subscription_extra"] as? [String: Any])?["quota"] as? [String: Any]
                        ?? base["quota"] as? [String: Any]
                }
                let usage = pack["usage"] as? [String: Any]
                metrics.used = number(usage?["credits_amount"]).flatMap { $0 >= 0 ? $0 : nil }
                if let limit = number(quota?["credits_limit"]) {
                    if limit == -1 {
                        metrics.total = .unlimited
                        metrics.remaining = .unlimited
                    } else if limit >= 0 {
                        metrics.total = .finite(limit)
                        if let used = metrics.used { metrics.remaining = .finite(max(limit - used, 0)) }
                    }
                }
                // is_cn_credits_converted describes credits already converted
                // by the server; JS applies NO further multiply/divide here.
                // A malformed conversion flag is not evidence of a known unit.
                if let flag = usage?["is_cn_credits_converted"], boolean(flag) == nil {
                    metrics = .unknown
                }
            }
            packs.append(Pack(endpoint: endpoint, category: category, metrics: metrics))
        }
        var result: [Endpoint: EndpointSummary] = [:]
        let scopes = Set(packs.map(\.endpoint))
        for endpoint in scopes.isEmpty ? Set([Endpoint.general]) : scopes {
            let items = packs.filter { $0.endpoint == endpoint }
            let uncertain = unknownScope || items.contains { $0.category == nil }
            let plan = uncertain ? .unknown : aggregate(items.filter { $0.category == .plan }.map(\.metrics))
            let extra = uncertain ? .unknown : aggregate(items.filter { $0.category == .extra }.map(\.metrics))
            // Remaining uses all visible, current packs in this endpoint,
            // rather than subtracting aggregate used (which fails with overuse).
            let remaining = uncertain ? nil : sum(items.map { $0.metrics.remaining })
            result[endpoint] = EndpointSummary(plan: plan, extra: extra, remaining: remaining)
        }
        return Self(endpoints: result, reportedTraeBalance: reportedTraeBalance,
                    reportedCombinedBalance: reportedCombinedBalance, fallbackValidBefore: fallbackValidBefore)
    }

    /// Official find(source === 1): never sum duplicates or skip an invalid first match.
    private static func traeBalance(_ value: Any?) -> Amount? {
        guard let rows = value as? [Any] else { return nil }
        for raw in rows {
            guard let row = raw as? [String: Any], integer(row["source"]) == 1 else { continue }
            return directAmount(row["total_balance"])
        }
        return nil
    }

    /// Unlike legacy pack numbers, official ns() does not coerce numeric strings.
    private static func directAmount(_ value: Any?) -> Amount? {
        guard let raw = value as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID() else { return nil }
        let n = raw.doubleValue
        guard n.isFinite else { return nil }
        if n == -1 { return .unlimited }
        return n >= 0 ? .finite(n) : nil
    }

    private static func aggregate(_ metrics: [Metrics]) -> Metrics {
        let used: Double?
        if !metrics.isEmpty, metrics.allSatisfy({ $0.used != nil }) {
            let value = metrics.reduce(0) { $0 + ($1.used ?? 0) }
            used = value.isFinite ? value : nil
        } else { used = nil }
        return Metrics(used: used, total: sum(metrics.map(\.total)), remaining: sum(metrics.map(\.remaining)))
    }
    private static func sum(_ values: [Amount?]) -> Amount? {
        guard !values.isEmpty, values.allSatisfy({ $0 != nil }) else { return nil }
        if values.contains(.unlimited) { return .unlimited }
        let total = values.reduce(0.0) { value, amount in
            if case .finite(let number)? = amount { return value + number }
            return value
        }
        return total.isFinite ? .finite(total) : nil
    }
    private static func boolean(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    private static func number(_ value: Any?) -> Double? {
        let parsed: Double?
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { parsed = n.doubleValue }
        else if let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parsed = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } else { parsed = nil }
        guard let parsed, parsed.isFinite else { return nil }
        return parsed
    }
    private static func integer(_ value: Any?) -> Int? {
        guard let raw = value as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID() else { return nil }
        let n = raw.doubleValue
        guard n.isFinite, n >= Double(Int32.min), n <= Double(Int32.max), n.rounded() == n else { return nil }
        return Int(n)
    }
    /// Same seconds/milliseconds/microseconds thresholds as official rr().
    private static func timestamp(_ value: Any?) -> TimeInterval? {
        guard let n = number(value), n > 0 else { return nil }
        if n < 1e11 { return n }
        if n >= 1e14 { return floor(n / 1_000) / 1_000 }
        return n / 1_000
    }
}

/// Independent read-only entitlement request; inherits the existing fixed CN
/// credential eligibility/header dressing, NOT the claim/status response model.
enum TraeCreditProtocol {
    static let url = URL(string: "https://api.trae.cn/trae/api/v2/pay/user_current_entitlement_list")!
    static func request(credential: TraeCheckInProtocol.Credential) throws -> URLRequest {
        var request = try TraeCheckInProtocol.request(.status, credential: credential)
        request.url = url
        request.httpBody = Data("{\"require_usage\":true,\"full_data\":true}".utf8)
        return request
    }
}
