import Foundation

@MainActor
final class Fixture {
    typealias Engine = WorkBuddyCheckInEngine
    var date = ISO8601DateFormatter().date(from: "2026-12-05T04:00:00Z")!
    var accounts: [String: Engine.Account] = [:]
    var checked: [String: Bool] = [:]
    var calls: [(String, String)] = []
    var code = 0
    var trialCode = 0
    var confirmPost = true
    var failurePath: String?
    var http = 200
    var malformed = false
    var missingCredit = false
    var reset: Date?
    var serverDate: Date?
    var onRequest: ((String) -> Void)?
    var pauseNext = false
    var suspended: CheckedContinuation<Void, Never>?
    lazy var engine = Engine(account: { self.accounts[$0] }, now: { self.date }) { acc, path in
        self.calls.append((acc.id, path))
        if self.pauseNext {
            self.pauseNext = false
            await withCheckedContinuation { self.suspended = $0 }
        }
        await Task.yield()
        self.onRequest?(path)
        if self.failurePath == path { throw URLError(.notConnectedToInternet) }
        if self.http != 200 { return .init(status: self.http, data: Data("PRIVATE SERVER BODY".utf8)) }
        if self.malformed { return .init(status: 200, data: Data("{}".utf8)) }
        var json: [String: Any] = ["code": 0]
        if path.hasSuffix("checkin-activity-status") {
            var value: [String: Any] = ["today_checked_in": self.checked[acc.id] ?? false, "streak_days": 7]
            if !self.missingCredit { value["today_credit"] = "12.50" }
            if let reset = self.reset { value["next_reset_at"] = reset.timeIntervalSince1970 }
            json["data"] = value
        } else if path.hasSuffix("daily-checkin") {
            json["code"] = self.code
            if self.confirmPost { self.checked[acc.id] = true }
        } else if path.hasSuffix("/trial") {
            json["code"] = self.trialCode
        } else if path.hasSuffix("get-user-resource-summary") {
            json["data"] = ["TotalCredits": "456.75"]
        } else { preconditionFailure("Unexpected endpoint") }
        return .init(status: 200, data: try JSONSerialization.data(withJSONObject: json), serverDate: self.serverDate)
    }
    init() { add("a"); add("b"); add("ai", region: .international) }
    func add(_ id: String, region: WorkBuddyRegion = .china, identity: String = "fixture-account", enabled: Bool = true, authenticated: Bool = true) {
        accounts[id] = .init(id: id, region: region, identity: identity, enabled: enabled, authenticated: authenticated)
    }
    func count(_ suffix: String, id: String? = nil) -> Int {
        calls.filter { $0.1.hasSuffix(suffix) && (id == nil || $0.0 == id) }.count
    }
}

struct Assertion: Error { let message: String }
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Assertion(message: message) }
}

@main
struct WorkBuddyFixtures {
    @MainActor static func main() async throws {
        var total = 0
        func test(_ name: String, _ body: @MainActor () async throws -> Void) async throws {
            try await body()
            total += 1
            print("PASS \(name)")
        }
        try await test("server already checked: no mutation; real reward and balance") {
            let f = Fixture(); f.checked["a"] = true
            await f.engine.run("a", intent: .manual)
            try expect(f.count("daily-checkin") == 0, "must not post for checked account")
            try expect(f.engine.checkedToday("a"), "server state should confirm today")
            try expect(f.engine.record("a")?.credit == 12.5, "actual reward")
            try expect(f.engine.record("a")?.balance == 456.75, "actual balance")
            try expect(f.engine.record("a")?.streak == 7, "actual streak")
        }
        try await test("successful POST is followed by status and balance") {
            let f = Fixture(); await f.engine.run("a", intent: .manual)
            try expect(f.count("daily-checkin") == 1, "one mutation")
            try expect(f.count("checkin-activity-status") == 2, "preflight and confirmation")
            try expect(f.count("get-user-resource-summary") == 1, "balance refreshed")
            try expect(f.engine.checkedToday("a"), "confirmed")
        }
        try await test("code 10001 is duplicate, followed by authoritative status") {
            let f = Fixture(); f.code = 10001
            await f.engine.run("a", intent: .manual)
            try expect(f.engine.checkedToday("a"), "duplicate confirmed by status")
            try expect(f.engine.record("a")?.error == nil, "duplicate is not failure")
        }
        try await test("successful response alone cannot fabricate today's success") {
            let f = Fixture(); f.confirmPost = false
            await f.engine.run("a", intent: .manual)
            try expect(!f.engine.checkedToday("a"), "unconfirmed mutation is not success")
            try expect(f.engine.record("a")?.error == .unconfirmed, "safe failure category")
            try expect(f.engine.record("a")?.credit == nil, "no imaginary reward")
        }
        try await test("401, 403, 500 and malformed JSON never produce success") {
            for status in [401, 403, 500, 200] {
                let f = Fixture(); f.http = status; f.malformed = status == 200
                await f.engine.run("a", intent: .manual)
                try expect(!f.engine.checkedToday("a"), "HTTP failure cannot confirm")
                try expect(f.count("daily-checkin") == 0, "unsafe preflight stops mutation")
                let encoded = try JSONEncoder().encode(f.engine.records)
                try expect(!String(decoding: encoded, as: UTF8.self).contains("PRIVATE"), "body not persisted")
            }
        }
        try await test("same-account concurrency shares a single flight") {
            let f = Fixture(); f.engine.setAutomatic(true, id: "a")
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<30 {
                    group.addTask { await f.engine.run("a", intent: index % 2 == 0 ? .manual : .automatic) }
                }
            }
            try expect(f.count("daily-checkin") == 1, "manual and auto must share gate")
        }
        try await test("manual action is not swallowed by a status-only flight") {
            let f = Fixture()
            let status = Task { await f.engine.run("a", intent: .status) }
            await Task.yield()
            let manual = Task { await f.engine.run("a", intent: .manual) }
            await status.value; await manual.value
            try expect(f.count("daily-checkin") == 1, "explicit action survives status join")
        }
        try await test("multi-instance opt-in and results remain isolated") {
            let f = Fixture(); f.engine.setAutomatic(true, id: "a")
            await f.engine.run("b", intent: .automatic)
            try expect(f.calls.isEmpty, "b defaults off")
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await f.engine.run("a", intent: .automatic) }
                group.addTask { await f.engine.run("b", intent: .manual) }
            }
            try expect(f.count("daily-checkin", id: "a") == 1, "a independent")
            try expect(f.count("daily-checkin", id: "b") == 1, "b independent")
            try expect(f.engine.record("b")?.automatic == false, "manual does not opt in")
        }
        try await test("Shanghai midnight, not device timezone, expires cache") {
            let f = Fixture(); f.date = ISO8601DateFormatter().date(from: "2026-12-05T15:59:59Z")!
            f.checked["a"] = true; f.engine.setAutomatic(true, id: "a")
            await f.engine.run("a", intent: .automatic)
            try expect(f.engine.checkedToday("a"), "valid just before China midnight")
            f.date = f.date.addingTimeInterval(2); f.checked["a"] = false
            try expect(!f.engine.checkedToday("a"), "expired at Shanghai midnight")
            await f.engine.run("a", intent: .automatic)
            try expect(f.count("daily-checkin") == 1, "next day is eligible")
            let utc = ISO8601DateFormatter().date(from: "2026-12-05T16:00:00Z")!
            try expect(WorkBuddyCheckInEngine.nextChinaMidnight(utc).timeIntervalSince(utc) == 86400, "fixed China calendar")
        }
        try await test("explicit server reset and server Date take priority") {
            let f = Fixture(); f.checked["a"] = true
            f.reset = f.date.addingTimeInterval(60)
            f.serverDate = f.date
            await f.engine.run("a", intent: .status)
            try expect(f.engine.record("a")?.confirmedUntil == f.reset, "honor server reset")
            f.date = f.date.addingTimeInterval(61)
            try expect(!f.engine.checkedToday("a"), "reset expires cached day")
        }
        try await test("network failure is throttled automatically but manually retryable") {
            let f = Fixture(); f.engine.setAutomatic(true, id: "a")
            f.failurePath = "/billing/meter/checkin-activity-status"
            await f.engine.run("a", intent: .automatic)
            let count = f.calls.count
            await f.engine.run("a", intent: .automatic)
            try expect(f.calls.count == count, "15 minute backoff")
            try expect(!f.engine.checkedToday("a"), "failure must not mark today")
            f.failurePath = nil
            await f.engine.run("a", intent: .manual)
            try expect(f.engine.checkedToday("a"), "manual bypasses auto backoff")
        }
        try await test("automatic retry becomes eligible after bounded backoff") {
            let f = Fixture(); f.engine.setAutomatic(true, id: "a")
            f.failurePath = "/billing/meter/checkin-activity-status"
            await f.engine.run("a", intent: .automatic)
            f.failurePath = nil; f.date = f.date.addingTimeInterval(901)
            await f.engine.run("a", intent: .automatic)
            try expect(f.engine.checkedToday("a"), "later active event may retry")
        }
        try await test("international is manual one-time only, including code 14051") {
            for code in [0, 14051] {
                let f = Fixture(); f.trialCode = code
                f.engine.setAutomatic(true, id: "ai")
                await f.engine.run("ai", intent: .automatic)
                try expect(f.calls.isEmpty, "international never daily schedules")
                await f.engine.run("ai", intent: .status)
                try expect(f.count("/trial") == 0, "viewing must not claim trial")
                await f.engine.run("ai", intent: .manual)
                await f.engine.run("ai", intent: .manual)
                f.date = f.date.addingTimeInterval(86400)
                await f.engine.run("ai", intent: .automatic)
                try expect(f.count("/trial") == 1, "one-time mutation")
                try expect(f.count("daily-checkin") == 0, "no daily endpoint")
                try expect(f.engine.record("ai")?.trialClaimed == true, "confirmed claim")
                try expect(!f.engine.checkedToday("ai"), "never labelled daily")
            }
        }
        try await test("off, disabled and logged-out accounts do not run") {
            let f = Fixture()
            await f.engine.run("a", intent: .automatic)
            f.add("b", enabled: false); f.engine.setAutomatic(true, id: "b")
            await f.engine.run("b", intent: .automatic)
            f.add("a", authenticated: false)
            await f.engine.run("a", intent: .manual)
            try expect(f.calls.isEmpty, "eligibility enforced")
        }
        try await test("turning off while status awaits prevents mutation") {
            let f = Fixture(); f.engine.setAutomatic(true, id: "a")
            f.onRequest = { _ in f.engine.setAutomatic(false, id: "a") }
            await f.engine.run("a", intent: .automatic)
            try expect(f.count("daily-checkin") == 0, "cancel before mutation")
            try expect(!f.engine.checkedToday("a"), "cancelled response discarded")
            try expect(!f.engine.busy("a"), "gate released")
        }
        try await test("disable/logout during an await discard stale writes") {
            for logout in [false, true] {
                let f = Fixture(); f.engine.setAutomatic(true, id: "a")
                f.onRequest = { _ in
                    if logout { f.accounts["a"] = nil } else { f.add("a", enabled: false) }
                    f.engine.reconcile(Array(f.accounts.keys))
                }
                await f.engine.run("a", intent: .automatic)
                try expect(f.count("daily-checkin") == 0, "no post after disable/logout")
                try expect(!f.engine.busy("a"), "cancel releases gate")
                try expect(!f.engine.checkedToday("a"), "no stale confirmation")
            }
        }
        try await test("account replacement clears old reward, day and opt-in") {
            let f = Fixture(); f.checked["a"] = true; f.engine.setAutomatic(true, id: "a")
            await f.engine.run("a", intent: .manual)
            f.add("a", identity: "different-account")
            f.engine.reconcile(Array(f.accounts.keys))
            try expect(f.engine.record("a") == nil, "new identity cannot inherit state")
            await f.engine.run("a", intent: .automatic)
            try expect(f.engine.record("a")?.automatic == false, "default off for new account")
            f.engine.reset("a")
            try expect(f.engine.record("a") == nil, "explicit same-ID credential replacement resets")
        }
        try await test("missing reward stays unknown; balance failure keeps confirmed day") {
            let f = Fixture(); f.missingCredit = true
            f.failurePath = "/billing/meter/get-user-resource-summary"
            await f.engine.run("a", intent: .manual)
            try expect(f.engine.checkedToday("a"), "status-confirmed day is retained")
            try expect(f.engine.record("a")?.credit == nil, "unknown is not zero")
            try expect(f.engine.record("a")?.balance == nil, "no invented balance")
            try expect(f.engine.record("a")?.error == .network, "balance error visible")
            let saved = try JSONEncoder().encode(f.engine.records)
            let restored = try JSONDecoder().decode([String: WorkBuddyCheckInEngine.Record].self, from: saved)
            try expect(restored == f.engine.records, "non-sensitive cache round trip")
        }
        try await test("pre-cancelled caller does not start work") {
            let f = Fixture()
            let task = Task { await f.engine.run("a", intent: .manual) }
            task.cancel(); await task.value
            try expect(f.calls.isEmpty, "cancelled waiter has no network work")
        }
        try await test("safe envelope categories and string/numeric duplicate codes") {
            for value in ["10001", "0"] {
                let reply = WorkBuddyCheckInEngine.Reply(status: 200, data: Data("{\"code\":\"\(value)\"}".utf8))
                let json = try WorkBuddyCheckInEngine.decode(reply)
                try expect(WorkBuddyCheckInEngine.code(json) == Int(value), "decode business code")
            }
            try expect(WorkBuddyCheckInEngine.alreadyChecked(["msg": "今日已签到"]), "explicit duplicate text")
            try expect(WorkBuddyCheckInEngine.number("nan") == nil, "nonfinite reward rejected")
        }
        try await test("last waiter cancellation prevents publication and mutation") {
            let f = Fixture(); f.pauseNext = true
            let task = Task { await f.engine.run("a", intent: .manual) }
            for _ in 0..<1000 {
                if f.suspended != nil { break }
                await Task.yield()
            }
            try expect(f.suspended != nil, "fixture must reach controlled suspension")
            task.cancel()
            for _ in 0..<1000 {
                if !f.engine.busy("a") { break }
                await Task.yield()
            }
            f.suspended?.resume(); f.suspended = nil
            await task.value
            try expect(!f.engine.busy("a"), "last cancellation releases gate")
            try expect(f.count("daily-checkin") == 0, "cancelled preflight cannot mutate")
            try expect(!f.engine.checkedToday("a"), "late result discarded")
        }
        try await test("cancelling one shared waiter preserves the other action") {
            let f = Fixture(); f.pauseNext = true
            let first = Task { await f.engine.run("a", intent: .manual) }
            for _ in 0..<1000 {
                if f.suspended != nil { break }
                await Task.yield()
            }
            try expect(f.suspended != nil, "fixture suspension")
            var joined = false
            let second = Task { joined = true; await f.engine.run("a", intent: .manual) }
            for _ in 0..<1000 {
                if joined { break }
                await Task.yield()
            }
            try expect(joined, "second waiter joined before cancellation")
            first.cancel()
            for _ in 0..<10 { await Task.yield() }
            try expect(f.engine.busy("a"), "remaining waiter keeps request alive")
            f.suspended?.resume(); f.suspended = nil
            await first.value; await second.value
            try expect(f.count("daily-checkin") == 1, "shared surviving action executes once")
            try expect(f.engine.checkedToday("a"), "surviving waiter obtains confirmed result")
        }
        print("PASS \(total) WorkBuddy offline Swift fixtures; no real requests")
    }
}
