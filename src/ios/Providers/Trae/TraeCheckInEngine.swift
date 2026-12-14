import Foundation

/// Production state machine, injected for offline fixtures. No calendar/day
/// inference or network implementation here. Only per-instance opt-in flags
/// may be persisted by the adapter; observations and cooldowns are in memory.
@MainActor
final class TraeCheckInEngine {
    typealias Wire = TraeCheckInProtocol
    enum Intent { case status, manual, automatic }
    struct Account: Equatable, Sendable {
        let id: String
        let identity: String
        let generation: UUID
        let configuration: UUID
    }
    struct Record: Equatable {
        var checkedIn: Bool?
        var statusCredits: Double? = nil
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
    private var visible = Set<String>()
    private var cooldowns: [String: (Account, Date)] = [:]
    private(set) var automatic: [String: Bool] = [:]
    private let now: () -> Date
    var changed: (() -> Void)?

    init(account: @escaping (String) -> Account?, now: @escaping () -> Date = Date.init,
         transport: @escaping (Account, Wire.Endpoint) async throws -> Wire.Reply) {
        self.account = account
        self.now = now
        self.transport = transport
    }
    func restoreAutomatic(_ flags: [String: Bool]) { automatic = flags }
    func setAutomatic(_ enabled: Bool, id: String) {
        automatic[id] = enabled
        visible.remove(id)
        // Synchronous revoke; even a transport that ignores cancellation cannot
        // use a previously returned false to send a claim after opt-out.
        flights.removeValue(forKey: id)?.task.cancel()
        records.removeValue(forKey: id)
        changed?()
    }
    func enterForeground(_ id: String) async {
        guard visible.insert(id).inserted else { return }
        await run(id, intent: .automatic)
    }
    func automaticCoolingDown(_ id: String) -> Bool {
        guard automatic[id] == true, let acc = account(id), let value = cooldowns[id] else { return false }
        return value.0 == acc && now() < value.1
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
        visible.remove(id)
        flights.removeValue(forKey: id)?.task.cancel()
        records.removeValue(forKey: id)
        changed?()
    }
    func resetAll() {
        for id in Set(records.keys).union(flights.keys).union(visible) { reset(id) }
    }
    func reconcile(_ ids: Set<String>) {
        for id in Set(records.keys).union(flights.keys).union(visible) {
            if !ids.contains(id) || (flights[id].map { account(id) != $0.account } ?? false)
                || (records[id].map { account(id) != $0.0 } ?? false) { reset(id) }
        }
    }

    func run(_ id: String, intent: Intent) async {
        guard !Task.isCancelled, let acc = account(id) else { return }
        if intent == .automatic && !visible.contains(id) { return }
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
                let firstStatus = try Wire.status(try await self.transport(acc, .status))
                let first = firstStatus.checkedIn
                try self.validate(acc, flightID)
                // Each new visible foreground entry queries status, even when
                // previously true. Cooldown gates claims, never invents a day.
                let cooling = self.cooldowns[id].map { $0.0 == acc && self.now() < $0.1 } ?? false
                let statusOnly = intent == .status || (intent == .automatic
                    && (self.automatic[id] != true || cooling))
                if first || statusOnly {
                    self.records[id] = (acc, Record(checkedIn: first, statusCredits: firstStatus.reportedCredits))
                } else {
                    // ONLY a successful status with a literal false reaches here.
                    try Wire.acceptedClaim(try await self.transport(acc, .claim))
                    try self.validate(acc, flightID)
                    let confirmation = try Wire.status(try await self.transport(acc, .status))
                    try self.validate(acc, flightID)
                    guard confirmation.checkedIn else { throw Wire.Failure.unconfirmed }
                    self.records[id] = (acc, Record(checkedIn: true, statusCredits: confirmation.reportedCredits))
                }
            } catch {
                // Cancellation/account changes never publish an old response.
                guard (try? self.validate(acc, flightID)) != nil else { return }
                if let failure = Wire.failure(error) {
                    self.records[id] = (acc, Record(error: failure))
                    self.cooldowns[id] = (acc, self.now().addingTimeInterval(15 * 60))
                } else {
                    self.records[id] = nil
                }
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
