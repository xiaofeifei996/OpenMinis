import Foundation

/// Credential-free UI cache. Reading this cache never invokes its loader.
/// A synchronous gate stamp makes external replacement invisible immediately,
/// even before the asynchronous Keychain resolver finishes.
@MainActor
final class WorkBuddyCheckInAccountCache {
    struct Descriptor: Equatable, Sendable {
        let id: String
        let region: WorkBuddyRegion
        let enabled: Bool
    }
    struct Resolution: Sendable {
        let stamp: WorkBuddyOAuthCredentialGate.Stamp
        let identity: String
        let authenticated: Bool
    }
    private struct Entry {
        let descriptor: Descriptor
        let resolution: Resolution
        let at: Date
    }
    private struct Flight {
        let id: UUID
        let stamp: WorkBuddyOAuthCredentialGate.Stamp
        let descriptor: Descriptor
        let task: Task<Void, Never>
    }
    private let descriptor: (String) -> Descriptor?
    private let load: (Descriptor) async -> Resolution?
    private let gate: WorkBuddyOAuthCredentialGate
    private let now: () -> Date
    private var entries: [String: Entry] = [:]
    private var flights: [String: Flight] = [:]

    init(gate: WorkBuddyOAuthCredentialGate = .shared,
         now: @escaping () -> Date = Date.init,
         descriptor: @escaping (String) -> Descriptor?,
         load: @escaping (Descriptor) async -> Resolution?) {
        self.gate = gate
        self.now = now
        self.descriptor = descriptor
        self.load = load
    }

    func account(_ id: String) -> WorkBuddyCheckInEngine.Account? {
        guard let current = descriptor(id), let entry = entries[id],
              current == entry.descriptor, gate.isCurrent(entry.resolution.stamp) else { return nil }
        return .init(id: id, region: current.region, identity: entry.resolution.identity,
                     enabled: current.enabled, authenticated: entry.resolution.authenticated,
                     credentialVersion: entry.resolution.stamp.generation)
    }

    func discard(_ id: String) {
        entries[id] = nil
        flights.removeValue(forKey: id)?.task.cancel()
    }

    func resolve(_ id: String, force: Bool = false) async {
        guard let current = descriptor(id) else { discard(id); return }
        if !force, account(id) != nil, let at = entries[id]?.at, now().timeIntervalSince(at) < 15 { return }
        if let flight = flights[id] {
            if !force, flight.descriptor == current, gate.isCurrent(flight.stamp) {
                await flight.task.value
                return
            }
            // A forced pre-send check must start AFTER token retrieval; do not
            // join an older snapshot that may predate external Keychain sync.
            flights.removeValue(forKey: id)?.task.cancel()
        }
        let flightId = UUID()
        let stamp = gate.stamp(instanceId: id)
        let task = Task {
            let value = await self.load(current)
            guard self.flights[id]?.id == flightId else { return }
            self.flights[id] = nil
            guard !Task.isCancelled, self.descriptor(id) == current,
                  self.gate.isCurrent(stamp), let value, value.stamp == stamp,
                  self.gate.isCurrent(value.stamp) else {
                self.entries[id] = nil
                return
            }
            self.entries[id] = Entry(descriptor: current, resolution: value, at: self.now())
        }
        flights[id] = Flight(id: flightId, stamp: stamp, descriptor: current, task: task)
        // Publication is inside the task: every coalesced waiter observes it.
        await task.value
    }
}

/// Disk access and JSON encoding stay off the UI actor. Revisions prevent
/// asynchronous older writes from replacing a more recent snapshot.
actor WorkBuddyCheckInPersistence {
    static let shared = WorkBuddyCheckInPersistence()
    private let key = "workbuddy.checkin.v1"
    private var revision: UInt64 = 0
    func load() -> [String: WorkBuddyCheckInEngine.Record] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: WorkBuddyCheckInEngine.Record].self, from: data)) ?? [:]
    }
    func save(_ records: [String: WorkBuddyCheckInEngine.Record], revision: UInt64) {
        guard revision > self.revision else { return }
        self.revision = revision
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
