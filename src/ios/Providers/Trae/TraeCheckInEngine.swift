import Foundation

/// Production state machine, injected for offline fixtures. No calendar/day
/// inference, persistence, automatic mutation, or network implementation here.
@MainActor
final class TraeCheckInEngine {
    typealias Wire = TraeCheckInProtocol
    enum Intent { case status, manual }
    struct Account: Equatable, Sendable {
        let id: String
        let identity: String
        let generation: UUID
        let configuration: String
    }
    struct Record: Equatable {
        var checkedIn: Bool?
        var error: Wire.Failure?
    }
    private struct Flight {
        let id: UUID
        let account: Account
        let task: Task<Void, Never>
    }
    private let account: (String) -> Account?
    private let transport: (Account, Wire.Endpoint) async throws -> Wire.Reply
    private var records: [String: (Account, Record)] = [:]
    private var flights: [String: Flight] = [:]
    var changed: (() -> Void)?

    init(account: @escaping (String) -> Account?,
         transport: @escaping (Account, Wire.Endpoint) async throws -> Wire.Reply) {
        self.account = account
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
        records.removeValue(forKey: id)
        changed?()
    }
    func resetAll() {
        for id in Set(records.keys).union(flights.keys) { reset(id) }
    }
    func reconcile(_ ids: Set<String>) {
        for id in Set(records.keys).union(flights.keys) {
            if !ids.contains(id) || (flights[id].map { account(id) != $0.account } ?? false)
                || (records[id].map { account(id) != $0.0 } ?? false) { reset(id) }
        }
    }

    func run(_ id: String, intent: Intent) async {
        guard let acc = account(id) else { return }
        if let old = flights[id] {
            if old.account == acc { return } // Single flight per identity/instance.
            reset(id)
        }
        let flightID = UUID()
        records[id] = (acc, Record()) // Discard old observations before each run.
        let task = Task { @MainActor in
            await Task.yield() // Publish flight before a synchronous fixture replies.
            do {
                try self.validate(acc, flightID)
                let first = try Wire.checkedIn(try await self.transport(acc, .status))
                try self.validate(acc, flightID)
                if first || intent == .status {
                    self.records[id] = (acc, Record(checkedIn: first))
                } else {
                    // ONLY a successful status with a literal false reaches here.
                    try Wire.acceptedClaim(try await self.transport(acc, .claim))
                    try self.validate(acc, flightID)
                    let confirmed = try Wire.checkedIn(try await self.transport(acc, .status))
                    try self.validate(acc, flightID)
                    guard confirmed else { throw Wire.Failure.unconfirmed }
                    self.records[id] = (acc, Record(checkedIn: true))
                }
            } catch {
                // Cancellation/account changes never publish an old response.
                guard (try? self.validate(acc, flightID)) != nil else { return }
                if error is CancellationError { return }
                self.records[id] = (acc, Record(error: error as? Wire.Failure ?? .network))
            }
            guard self.flights[id]?.id == flightID else { return }
            self.flights[id] = nil
            self.changed?()
        }
        flights[id] = Flight(id: flightID, account: acc, task: task)
        changed?()
        await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        // Only this waiter may clean up its cancelled flight.
        if flights[id]?.id == flightID {
            flights[id] = nil
            records[id] = nil
            changed?()
        }
    }
    private func validate(_ acc: Account, _ flightID: UUID) throws {
        try Task.checkCancellation()
        guard flights[acc.id]?.id == flightID, account(acc.id) == acc else {
            throw CancellationError()
        }
    }
}
