import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// No credentials or raw responses are retained here. The same engine is compiled
/// by the offline fixtures and the iOS app. All state transitions are MainActor.
@MainActor
final class WorkBuddyCheckInEngine {
    enum Intent { case status, manual, automatic }
    struct Account: Equatable, Sendable {
        let id: String
        let region: WorkBuddyRegion
        /// Non-reversible account identity, never an access/refresh token.
        let identity: String
        let enabled: Bool
        let authenticated: Bool
        /// Process-local revocation epoch, not persisted and not a credential.
        var credentialVersion: UUID? = nil
        /// Credential-free configuration epoch, including enable/endpoint ABA.
        var configurationVersion: UUID? = nil
    }
    struct Record: Codable, Equatable, Sendable {
        var identity: String
        var automatic = false
        var confirmedUntil: Date?
        var credit: Double?
        var streak: Int?
        var balance: Double?
        var credits: WorkBuddyCreditSummary?
        var trialClaimed = false
        var retryAfter: Date?
        var error: Failure?
    }
    enum Failure: String, Codable, Error, Sendable {
        case authentication, network, server, invalidResponse, unconfirmed
    }
    struct Reply {
        let status: Int
        let data: Data
        var serverDate: Date? = nil
    }
    typealias Transport = (Account, String) async throws -> Reply
    private struct Flight {
        let generation: UUID
        let account: Account
        let intent: Intent
        let task: Task<Void, Never>
        var waiters: Set<UUID>
    }
    private(set) var records: [String: Record]
    private var touched = Set<String>()
    private var flights: [String: Flight] = [:]
    private let account: (String) -> Account?
    private let transport: Transport
    private let now: () -> Date
    var changed: (() -> Void)?
    /// Runs once for a new accepted flight, never for coalesced/late waiters.
    var balanceRefreshStarted: ((Account) -> Void)?
    /// A successful resource summary accepted by THIS live engine flight only.
    /// Transport completion, status rewards and restored records cannot invoke it.
    var balanceObserved: ((Account, Double?) -> Void)?

    init(records: [String: Record] = [:], account: @escaping (String) -> Account?,
         now: @escaping () -> Date = Date.init, transport: @escaping Transport) {
        self.records = records
        self.account = account
        self.now = now
        self.transport = transport
    }

    static func nextChinaMidnight(_ date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date))!
    }

    func record(_ id: String) -> Record? {
        guard let acc = account(id), records[id]?.identity == acc.identity,
              acc.authenticated else { return nil }
        return records[id]
    }
    func checkedToday(_ id: String) -> Bool {
        guard let until = record(id)?.confirmedUntil else { return false }
        return now() < until
    }
    func busy(_ id: String) -> Bool { flights[id] != nil }

    /// Restore once after asynchronous disk load, without replacing new state.
    func restore(_ saved: [String: Record]) {
        for (id, record) in saved where records[id] == nil && !touched.contains(id) { records[id] = record }
        changed?()
    }

    func reconcile(_ ids: [String]) {
        for id in Set(records.keys).union(flights.keys) {
            guard ids.contains(id) else { reset(id); continue }
            // nil means identity is still resolving/revoked, not logout. Hide
            // and cancel while unresolved; keep opt-in until identity is known.
            guard let acc = account(id) else { cancel(id); continue }
            guard acc.authenticated, records[id]?.identity == acc.identity else { reset(id); continue }
            if !acc.enabled { cancel(id) }
        }
    }
    func reset(_ id: String) {
        touched.insert(id)
        cancel(id)
        if records.removeValue(forKey: id) != nil { changed?() }
    }
    private func cancel(_ id: String) {
        if let flight = flights.removeValue(forKey: id) {
            flight.task.cancel()
            changed?()
        }
    }
    func setAutomatic(_ enabled: Bool, id: String) {
        guard let acc = account(id), acc.region == .china, acc.authenticated else { return }
        if records[id]?.identity != acc.identity { reset(id) }
        var value = records[id] ?? Record(identity: acc.identity)
        value.automatic = enabled
        records[id] = value
        if !enabled { cancel(id) }
        changed?()
    }

    func run(_ id: String, intent: Intent) async {
        guard !Task.isCancelled, let acc = account(id), acc.enabled, acc.authenticated else { return }
        if records[id]?.identity != acc.identity { reset(id) }
        if records[id] == nil { records[id] = Record(identity: acc.identity) }
        if intent == .automatic {
            guard acc.region == .china, records[id]?.automatic == true,
                  (records[id]?.retryAfter ?? .distantPast) <= now() else { return }
        }
        // A checked day suppresses another claim, not a foreground balance read.
        // Never join a request accepted for an earlier account/configuration.
        if let flight = flights[id], flight.account != acc { cancel(id) }
        let waiter = UUID()
        if let flight = flights[id] {
            flights[id]?.waiters.insert(waiter)
            await wait(id, flight: flight, waiter: waiter)
            // A status-only view refresh must not swallow an explicit check-in.
            if flight.intent == .status && intent != .status && !Task.isCancelled,
               account(id) == acc {
                await run(id, intent: intent)
            }
            return
        }
        let generation = UUID()
        let task = Task { await self.perform(acc, intent: intent, generation: generation) }
        let flight = Flight(generation: generation, account: acc, intent: intent, task: task, waiters: [waiter])
        flights[id] = flight
        changed?()
        await wait(id, flight: flight, waiter: waiter)
    }

    private func wait(_ id: String, flight: Flight, waiter: UUID) async {
        // Cancelling one observer must not cancel another observer's action.
        // Once all waiters leave, cancel the owned request and discard results.
        await withTaskCancellationHandler(operation: {
            await flight.task.value
        }, onCancel: {
            Task { @MainActor in
                guard self.flights[id]?.generation == flight.generation else { return }
                self.flights[id]?.waiters.remove(waiter)
                if self.flights[id]?.waiters.isEmpty == true { self.cancel(id) }
            }
        })
        if flights[id]?.generation == flight.generation { flights[id] = nil; changed?() }
    }

    private func valid(_ acc: Account, _ intent: Intent, _ generation: UUID) -> Bool {
        guard !Task.isCancelled, flights[acc.id]?.generation == generation,
              account(acc.id) == acc, acc.enabled, acc.authenticated else { return false }
        return intent != .automatic || records[acc.id]?.automatic == true
    }
    private func perform(_ acc: Account, intent: Intent, generation: UUID) async {
        let id = acc.id
        do {
            guard valid(acc, intent, generation) else { return }
            // A restored/confirmed day permits a read, never an extra automatic
            // claim, even if this flight's status later reports false.
            let mayClaim = intent != .status && (intent != .automatic || !checkedToday(id))
            balanceRefreshStarted?(acc)
            records[id]?.error = nil
            // A status read is just a refresh of the existing snapshot. Keep
            // the last confirmed balance visible while the request is in flight
            // and if it fails; the footer reports staleness/errors separately.
            // Explicit check-in/automatic claim still clear the old amount, so
            // a failed mutating operation cannot masquerade as current data.
            if intent != .status {
                records[id]?.balance = nil
                records[id]?.credits = nil
            }
            changed?()
            if acc.region == .international {
                // Never invoked by the daily scheduler. No daily status endpoint exists.
                if intent == .manual && records[id]?.trialClaimed != true {
                    let reply = try await transport(acc, "/billing/ide/trial")
                    guard valid(acc, intent, generation) else { return }
                    let json = try Self.decode(reply)
                    let code = Self.code(json)
                    guard code == 0 || code == 14051 else { throw Failure.server }
                    records[id]?.trialClaimed = true
                }
            } else {
                try await status(acc, intent, generation)
                guard valid(acc, intent, generation) else { return }
                if mayClaim && !checkedToday(id) {
                    let reply = try await transport(acc, "/billing/meter/daily-checkin")
                    guard valid(acc, intent, generation) else { return }
                    let json = try Self.decode(reply)
                    // 10001 (or the explicit already-checked message) is NOT a
                    // failure; still read status to get the actual reward.
                    let duplicate = Self.code(json) == 10001 || Self.alreadyChecked(json)
                    guard Self.code(json) == 0 || duplicate else { throw Failure.server }
                    try await status(acc, intent, generation)
                    guard valid(acc, intent, generation) else { return }
                    // Even a successful POST cannot fabricate today's date/reward.
                    guard checkedToday(id) else { throw Failure.unconfirmed }
                }
            }
            guard valid(acc, intent, generation) else { return }
            let summary = try await transport(acc, "/billing/meter/get-user-resource-summary")
            guard valid(acc, intent, generation) else { return }
            let json = try Self.decode(summary)
            guard Self.code(json) == 0, let data = json["data"] as? [String: Any] else { throw Failure.invalidResponse }
            let credits = WorkBuddyCreditSummary.parse(data)
            guard let remaining = credits.remainingCredits else { throw Failure.invalidResponse }
            guard valid(acc, intent, generation) else { return }
            records[id]?.credits = credits
            records[id]?.balance = remaining
            records[id]?.retryAfter = nil
            balanceObserved?(acc, remaining)
        } catch {
            guard valid(acc, intent, generation) else { return }
            // Whitelisted error categories only; no server text, tokens or PII.
            records[id]?.error = (error as? Failure) ?? .network
            records[id]?.retryAfter = now().addingTimeInterval(15 * 60)
        }
        if valid(acc, intent, generation) { changed?() }
    }

    private func status(_ acc: Account, _ intent: Intent, _ generation: UUID) async throws {
        let reply = try await transport(acc, "/billing/meter/checkin-activity-status")
        guard valid(acc, intent, generation) else { throw CancellationError() }
        let json = try Self.decode(reply)
        guard Self.code(json) == 0, let data = json["data"] as? [String: Any],
              let checked = data["today_checked_in"] as? Bool else { throw Failure.invalidResponse }
        let observed = reply.serverDate ?? now()
        // Prefer an explicit server reset when present, otherwise CN reset is
        // Shanghai midnight (not the phone's calendar/time zone).
        let reset = Self.timestamp(data["next_reset_at"] ?? data["reset_at"])
        records[acc.id]?.confirmedUntil = checked
            ? ((reset != nil && reset! > observed) ? reset : Self.nextChinaMidnight(observed)) : nil
        records[acc.id]?.credit = checked ? Self.number(data["today_credit"]) : nil
        records[acc.id]?.streak = (data["streak_days"] as? NSNumber)?.intValue
        changed?()
    }

    static func decode(_ reply: Reply) throws -> [String: Any] {
        if reply.status == 401 || reply.status == 403 { throw Failure.authentication }
        guard (200..<300).contains(reply.status) else { throw Failure.server }
        guard let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any],
              json["error"] == nil || json["error"] is NSNull else { throw Failure.invalidResponse }
        let value = code(json)
        if value == 1001 || value == 401 || value == 11201 { throw Failure.authentication }
        // Missing code is accepted only for explicit duplicate messages, never
        // treated as an otherwise successful empty object.
        return json
    }
    static func code(_ json: [String: Any]) -> Int? {
        if let value = json["code"] as? Int { return value }
        return (json["code"] as? String).flatMap(Int.init)
    }
    static func alreadyChecked(_ json: [String: Any]) -> Bool {
        let message = (json["msg"] as? String) ?? (json["message"] as? String) ?? ""
        return message.contains("已签到") || message.contains("今日已签")
    }
    static func number(_ value: Any?) -> Double? {
        let number = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        return number.flatMap { $0.isFinite ? $0 : nil }
    }
    static func timestamp(_ value: Any?) -> Date? {
        if let number = number(value) {
            return Date(timeIntervalSince1970: number > 10_000_000_000 ? number / 1000 : number)
        }
        return (value as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
    }
}
