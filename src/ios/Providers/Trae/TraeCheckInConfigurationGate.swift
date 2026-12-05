import Foundation

/// Foundation-only production adapter, shared by config.didSet and offline
/// fixtures. Actor isolation makes every config transition (including ABA)
/// visible before any suspended preparation/status can resume on MainActor.
@MainActor
final class TraeCheckInConfigurationGate {
    static let shared = TraeCheckInConfigurationGate()

    struct Configuration: Equatable, Sendable {
        let id: String
        let providerType: String
        let credentialType: String
        let isEnabled: Bool
        let customBaseURL: String?

        var supports: Bool { providerType == "trae" || providerType == "traeInternational" }
        var eligible: Bool {
            providerType == "trae" && credentialType == "oauth" && isEnabled && customBaseURL == nil
        }
    }

    private var generations: [String: UUID] = [:]
    private let credentials: TraeCheckInCredentialGate

    init(credentials: TraeCheckInCredentialGate = .shared) {
        self.credentials = credentials
    }

    func generation(for configuration: Configuration) -> UUID? {
        guard configuration.eligible else { return nil }
        if generations[configuration.id] == nil { generations[configuration.id] = UUID() }
        return generations[configuration.id]
    }

    /// Called synchronously for ALL config assignments, not just save(). Only
    /// check-in identity/eligibility fields are projected: edits to model lists,
    /// names, groups or other instances must not revoke a valid observation.
    /// Keep tombstone generations across deletion/restoration in this process.
    func apply(previous: [Configuration], current: [Configuration], revoke: (String) -> Void) {
        let before = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in Set(before.keys).union(after.keys) {
            guard before[id] != after[id],
                  before[id]?.supports == true || after[id]?.supports == true else { continue }
            generations[id] = UUID()
            // Lock order is the credential gate's ioLock -> generationLock.
            // It never calls MainActor while locked; cancellation runs unlocked.
            credentials.invalidate(id)
            revoke(id) // clears preparation, resolution AND engine flight now
        }
    }
}
