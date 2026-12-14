import Foundation
import CoreFoundation

/// Billing body.data fields verified against the vendor's public usage UI.
/// Never derive used = total - remaining: frozen credits/omitted fields exist.
struct WorkBuddyCreditSummary: Codable, Equatable, Sendable {
    struct Metrics: Codable, Equatable, Sendable {
        var total: Double?
        var used: Double?
        var remaining: Double?

        init(_ row: [String: Any]) {
            total = WorkBuddyCreditSummary.number(row["CycleTotalCapacity"])
            used = WorkBuddyCreditSummary.number(row["CycleUsedCapacity"])
            remaining = WorkBuddyCreditSummary.number(row["CycleRemainCapacity"])
        }
        private init(total: Double?, used: Double?, remaining: Double?) {
            self.total = total; self.used = used; self.remaining = remaining
        }
        static func aggregate(_ rows: [Metrics]) -> Metrics? {
            guard !rows.isEmpty else { return nil }
            func sum(_ values: [Double?]) -> Double? {
                guard values.allSatisfy({ $0 != nil }) else { return nil }
                let result = values.compactMap { $0 }.reduce(0, +)
                return result.isFinite ? result : nil
            }
            return Metrics(total: sum(rows.map(\.total)), used: sum(rows.map(\.used)),
                           remaining: sum(rows.map(\.remaining)))
        }
    }

    var remainingCredits: Double?
    var planBase: Metrics?
    var planBonus: Metrics?
    var addon: Metrics?
    var benefit: Metrics?

    // An absent category is unknown, NOT an invented zero contribution.
    // Require both categories for the combined row, and all present members
    // for each metric. Each category's partial metrics remain available below.
    var plan: Metrics? {
        guard let planBase, let planBonus else { return nil }
        return Metrics.aggregate([planBase, planBonus])
    }
    var extra: Metrics? {
        guard let addon, let benefit else { return nil }
        return Metrics.aggregate([addon, benefit])
    }

    static func parse(_ data: [String: Any]) -> Self {
        let rows = data["CreditGroups"] as? [[String: Any]] ?? []
        func group(_ kind: String) -> Metrics? {
            Metrics.aggregate(rows.filter { ($0["Kind"] as? String) == kind }.map(Metrics.init))
        }
        return Self(remainingCredits: number(data["TotalCredits"]),
                    planBase: group("plan_base"), planBonus: group("plan_bonus"),
                    addon: group("addon"), benefit: group("benefit"))
    }

    static func number(_ value: Any?) -> Double? {
        let result: Double?
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            result = number.doubleValue
        } else if let text = value as? String {
            result = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } else { result = nil }
        return result.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}
