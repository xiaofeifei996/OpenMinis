import Foundation

/// Short generation reads never queue behind Keychain I/O. All native TRAE
/// string writes/deletes use mutate(), including imports and token rotations.
/// No credential bytes live here. Cancellation executes outside the lock.
final class TraeCheckInCredentialGate: @unchecked Sendable {
    static let shared = TraeCheckInCredentialGate()
    struct Stamp: Equatable, Sendable {
        let instanceId: String
        let generation: UUID
    }
    private let ioLock = NSLock()
    private let generationLock = NSLock()
    private var generations: [String: UUID] = [:]
    private var flights: [String: (UUID, () -> Void)] = [:]

    func stamp(_ id: String) -> Stamp {
        generationLock.lock()
        defer { generationLock.unlock() }
        if generations[id] == nil { generations[id] = UUID() }
        return Stamp(instanceId: id, generation: generations[id]!)
    }
    func isCurrent(_ stamp: Stamp) -> Bool {
        self.stamp(stamp.instanceId) == stamp
    }
    /// Config revocation shares the exact credential/flight fencing path.
    /// No actor callback or cancellation executes while either lock is held.
    func invalidate(_ id: String) {
        mutate(id) { }
    }
    func snapshot<Value>(_ id: String, read: () -> Value) -> (Stamp, Value) {
        ioLock.lock()
        defer { ioLock.unlock() }
        return (stamp(id), read())
    }
    @discardableResult
    func mutate<Value>(_ id: String, write: () -> Value) -> Value {
        ioLock.lock()
        generationLock.lock()
        generations[id] = UUID()
        generationLock.unlock()
        let old = flights.removeValue(forKey: id)
        let value = write()
        ioLock.unlock()
        old?.1()
        return value
    }
    @discardableResult
    func register(_ stamp: Stamp, flight: UUID, cancel: @escaping () -> Void) -> Bool {
        ioLock.lock()
        let valid = isCurrent(stamp)
        if valid { flights[stamp.instanceId] = (flight, cancel) }
        ioLock.unlock()
        if !valid { cancel() }
        return valid
    }
    func unregister(_ stamp: Stamp, flight: UUID) {
        ioLock.lock()
        defer { ioLock.unlock() }
        if flights[stamp.instanceId]?.0 == flight { flights[stamp.instanceId] = nil }
    }
}
