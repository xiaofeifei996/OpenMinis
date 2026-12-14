import Foundation

/// Process-local, credential-free revocation fence. All closures are synchronous:
/// never await, call a public Keychain mutation, or enter MainActor while locked.
/// Reads, explicit mutations and refresh commits share the same lock, so checking
/// a generation and writing *all* rotated fields is one indivisible operation.
final class WorkBuddyOAuthCredentialGate: @unchecked Sendable {
    static let shared = WorkBuddyOAuthCredentialGate()

    struct Stamp: Equatable, Sendable {
        let instanceId: String
        let generation: UUID
    }
    private struct Flight {
        let stamp: Stamp
        let id: UUID
        let cancel: () -> Void
    }
    // Never hold this short lock while doing persistence. UI stamp checks must
    // not queue behind a Keychain read/rotation on the I/O lock below.
    private let generationLock = NSLock()
    private let lock = NSLock()
    private var generations: [String: UUID] = [:]
    private var flights: [String: Flight] = [:]

    private func stampLocked(_ instanceId: String) -> Stamp {
        generationLock.lock()
        defer { generationLock.unlock() }
        if generations[instanceId] == nil { generations[instanceId] = UUID() }
        return Stamp(instanceId: instanceId, generation: generations[instanceId]!)
    }

    /// Cheap credential-free generation read, including first use.
    func stamp(instanceId: String) -> Stamp { stampLocked(instanceId) }

    func snapshot<Value>(instanceId: String, read: () -> Value) -> (Stamp, Value) {
        lock.lock()
        defer { lock.unlock() }
        return (stampLocked(instanceId), read())
    }

    func isCurrent(_ stamp: Stamp) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generations[stamp.instanceId] == stamp.generation
    }

    /// Invalidate synchronously even when invoked by a non-MainActor importer.
    /// Cancellation runs after unlocking: cancellation handlers may reenter us.
    @discardableResult
    func mutate<Value>(instanceId: String, write: () -> Value) -> Value {
        lock.lock()
        generationLock.lock()
        generations[instanceId] = UUID()
        generationLock.unlock()
        let previous = flights.removeValue(forKey: instanceId)
        let result = write()
        lock.unlock()
        previous?.cancel()
        return result
    }

    func invalidate(instanceId: String) {
        mutate(instanceId: instanceId) {}
    }

    /// No check/write gap. `write` must use raw persistence, NOT mutate().
    func commit(_ stamp: Stamp, write: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard isCurrent(stamp) else { return false }
        return write()
    }

    @discardableResult
    func register(_ stamp: Stamp, id: UUID, cancel: @escaping () -> Void) -> Bool {
        lock.lock()
        let current = isCurrent(stamp)
        if current { flights[stamp.instanceId] = Flight(stamp: stamp, id: id, cancel: cancel) }
        lock.unlock()
        if !current { cancel() }
        return current
    }

    func unregister(_ stamp: Stamp, id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        // An old task's deferred cleanup cannot unhook a newer task.
        if flights[stamp.instanceId]?.stamp == stamp, flights[stamp.instanceId]?.id == id {
            flights[stamp.instanceId] = nil
        }
    }
}
