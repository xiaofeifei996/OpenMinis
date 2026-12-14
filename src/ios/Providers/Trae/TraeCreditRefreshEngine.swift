import Foundation

/// In-memory, account/configuration-bound entitlement observations. Injected
/// transport compiles in offline tests; the Store supplies its fenced session.
@MainActor
final class TraeCreditRefreshEngine {
    typealias Account = TraeCheckInEngine.Account
    typealias Wire = TraeCheckInProtocol
    struct Record: Equatable {
        var summary: TraeCreditSummary?
        var error: Wire.Failure?
    }
    private struct Flight {
        let id: UUID
        let account: Account
        let task: Task<Void, Never>
    }
    private let account: (String) -> Account?
    private let transport: (Account) async throws -> Wire.Reply
    private let now: () -> Date
    private var records: [String: (Account, Record)] = [:]
    private var flights: [String: Flight] = [:]
    var changed: (() -> Void)?
    /// Only a parsed, post-await/post-parse validated flight may publish balance.
    var balanceObserved: ((Account, TraeCreditSummary) -> Void)?

    init(account: @escaping (String) -> Account?, now: @escaping () -> Date = Date.init,
         transport: @escaping (Account) async throws -> Wire.Reply) {
        self.account = account
        self.now = now
        self.transport = transport
    }
    func record(_ id: String) -> Record? {
        guard let pair = records[id], account(id) == pair.0 else { return nil }
        return pair.1
    }
    func busy(_ id: String) -> Bool {
        guard let flight = flights[id] else { return false }
        return account(id) == flight.account
    }
    func reset(_ id: String) {
        flights.removeValue(forKey: id)?.task.cancel()
        records[id] = nil
        changed?()
    }
    func resetAll() {
        for id in Set(records.keys).union(flights.keys) { reset(id) }
    }
    func refresh(_ id: String) async {
        guard !Task.isCancelled, let acc = account(id) else { return }
        if let flight = flights[id] {
            if flight.account == acc { return }
            reset(id)
        }
        let flightID = UUID()
        records[id] = nil // A failed new refresh must not show a stale balance.
        let task = Task { @MainActor in
            await Task.yield()
            do {
                try self.validate(acc, flightID)
                let reply = try await self.transport(acc)
                try self.validate(acc, flightID)
                let summary = try TraeCreditSummary.parse(reply, now: self.now())
                try self.validate(acc, flightID)
                self.records[id] = (acc, Record(summary: summary))
                self.balanceObserved?(acc, summary)
            } catch {
                guard (try? self.validate(acc, flightID)) != nil else { return }
                if let failure = Wire.failure(error) {
                    self.records[id] = (acc, Record(error: failure))
                }
            }
            guard self.flights[id]?.id == flightID else { return }
            self.flights[id] = nil
            self.changed?()
        }
        flights[id] = Flight(id: flightID, account: acc, task: task)
        changed?()
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if flights[id]?.id == flightID {
            flights[id] = nil
            records[id] = nil
            changed?()
        }
    }
    private func validate(_ acc: Account, _ flightID: UUID) throws {
        try Task.checkCancellation()
        guard flights[acc.id]?.id == flightID, account(acc.id) == acc else { throw CancellationError() }
    }
}

/// Presentation of parsed values, also exercised offline. No fixture/UI defaults.
enum TraeCreditDisplay {
    static func amount(_ value: TraeCreditSummary.Amount?, locale: Locale = .current) -> String {
        guard let value else { return "—" }
        switch value {
        case .unlimited: return "∞"
        case .finite(let number):
            let formatter = NumberFormatter()
            formatter.locale = locale
            formatter.numberStyle = .decimal
            formatter.minimumFractionDigits = 0
            formatter.maximumFractionDigits = 2
            return formatter.string(from: NSNumber(value: number)) ?? "—"
        }
    }
    static func usedTotal(_ value: TraeCreditSummary.Metrics?, locale: Locale = .current) -> String {
        let used = value?.used.map { TraeCreditSummary.Amount.finite($0) }
        return amount(used, locale: locale) + " / " + amount(value?.total, locale: locale)
    }
}
