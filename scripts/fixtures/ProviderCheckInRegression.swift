// Synthetic replies only. Compile with production engines, not app stores or login flows.
import Foundation

@main @MainActor
struct ProviderCheckInRegression {
    static func main() async throws {
        try await trae()
        await workBuddy()
        print("PASS Swift: Trae and WorkBuddy China check-in and credits")
    }

    static func trae() async throws {
        typealias Engine = TraeCheckInEngine
        typealias Wire = TraeCheckInProtocol
        func reply(_ json: String) -> Wire.Reply { .init(status: 200, data: Data(json.utf8)) }
        let account = Engine.Account(id: "t", identity: "fixture", generation: UUID(), configuration: UUID())
        var calls: [String] = []
        var confirmed = false
        let engine = Engine(account: { _ in account }) { _, endpoint in
            calls.append(endpoint.rawValue)
            if endpoint == .claim { return reply(#"{"code":0}"#) }
            return reply(confirmed && calls.count == 3 ? #"{"checked_in":true}"# : #"{"checked_in":false}"#)
        }
        await engine.enterForeground("t")
        precondition(calls == ["status"], "automatic claim must be opt-in")
        calls.removeAll()
        await engine.run("t", intent: .manual)
        precondition(calls == ["status", "claim", "status"] && engine.record("t")?.error == .unconfirmed)
        calls.removeAll()
        confirmed = true
        await engine.run("t", intent: .manual)
        precondition(calls == ["status", "claim", "status"] && engine.record("t")?.checkedIn == true)
        do {
            _ = try Wire.status(reply(#"{"checked_in":0}"#))
            preconditionFailure("numeric status accepted as a Boolean")
        } catch Wire.Failure.invalidResponse {}
        let direct = try TraeCreditSummary.parse(reply(#"{"total_balance":90,"balance_summary":[{"source":2,"total_balance":70},{"source":1,"total_balance":20}]}"#))
        precondition(direct.traeRemainingBalance == .finite(20))
        let combined = try TraeCreditSummary.parse(reply(#"{"total_balance":90,"credits":5}"#))
        precondition(combined.traeRemainingBalance == nil, "combined balance is not Trae balance")
    }

    static func workBuddy() async {
        typealias Engine = WorkBuddyCheckInEngine
        let account = Engine.Account(id: "w", region: .china, identity: "fixture", enabled: true, authenticated: true)
        let status = "checkin-activity-status", claim = "daily-checkin", summary = "get-user-resource-summary"
        var calls: [String] = []
        var checked = false
        var now = Date(timeIntervalSince1970: 1_704_067_200) // 2024-01-01 08:00 Shanghai
        let engine = Engine(account: { _ in account }, now: { now }) { _, path in
            let action = String(path.split(separator: "/").last!)
            calls.append(action)
            let json: String
            switch action {
            case status:
                json = checked ? #"{"code":0,"data":{"today_checked_in":true,"today_credit":3}}"#
                               : #"{"code":0,"data":{"today_checked_in":false}}"#
            case claim:
                checked = true
                json = #"{"code":0}"#
            case summary:
                json = #"{"code":0,"data":{"TotalCredits":"42.5"}}"#
            default: preconditionFailure("unexpected operation")
            }
            return .init(status: 200, data: Data(json.utf8))
        }
        await engine.run("w", intent: .automatic)
        precondition(calls.isEmpty)
        engine.setAutomatic(true, id: "w")
        await engine.run("w", intent: .automatic)
        precondition(calls == [status, claim, status, summary])
        precondition(engine.checkedToday("w") && engine.record("w")?.credit == 3 && engine.record("w")?.balance == 42.5)
        calls.removeAll()
        await engine.run("w", intent: .automatic)
        precondition(calls == [status, summary], "confirmed day must not claim twice")
        now.addTimeInterval(16 * 3600)
        precondition(!engine.checkedToday("w"), "Shanghai midnight expires confirmation")

        // A passive page/status refresh preserves the last good balance both
        // while loading and on failure; a mutating manual attempt does not.
        var observedDuringStatus: Double?
        var preserved: Engine!
        preserved = Engine(records: ["w": Engine.Record(identity: "fixture", balance: 42.5)],
                           account: { _ in account }, now: { now }) { _, _ in
            observedDuringStatus = preserved.record("w")?.balance
            throw Engine.Failure.network
        }
        await preserved.run("w", intent: .status)
        precondition(observedDuringStatus == 42.5 && preserved.record("w")?.balance == 42.5,
                     "status refresh must preserve the last confirmed balance on failure")
        precondition(preserved.record("w")?.error == .network)
        var failedClaim: Engine!
        failedClaim = Engine(records: ["w": Engine.Record(identity: "fixture", balance: 42.5)],
                             account: { _ in account }, now: { now }) { _, _ in
            throw Engine.Failure.network
        }
        await failedClaim.run("w", intent: .manual)
        precondition(failedClaim.record("w")?.balance == nil,
                     "failed mutating check-in must not present stale balance as fresh")

        // A nominally successful summary without a usable total is not a new
        // balance; keep the cached amount and expose a refresh error instead.
        var missingTotal: Engine!
        missingTotal = Engine(records: ["w": Engine.Record(identity: "fixture", balance: 42.5)],
                             account: { _ in account }, now: { now }) { _, path in
            if path.hasSuffix(status) {
                return .init(status: 200,
                    data: Data(#"{"code":0,"data":{"today_checked_in":false}}"#.utf8))
            }
            return .init(status: 200, data: Data(#"{"code":0,"data":{}}"#.utf8))
        }
        await missingTotal.run("w", intent: .status)
        precondition(missingTotal.record("w")?.balance == 42.5 && missingTotal.record("w")?.error == .invalidResponse,
                     "missing TotalCredits must not erase the last confirmed balance")

        let partial = WorkBuddyCreditSummary.parse(["TotalCredits": true, "CreditGroups": [["Kind": "plan_base", "CycleTotalCapacity": 5, "CycleRemainCapacity": 2]]])
        precondition(partial.remainingCredits == nil && partial.planBase?.used == nil && partial.plan == nil)
    }
}
