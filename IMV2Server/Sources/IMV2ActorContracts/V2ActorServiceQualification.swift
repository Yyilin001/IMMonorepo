import Foundation
import Synchronization

/// Local permission for one process incarnation. Database ownership and partition leases
/// are verified separately. Only starting a new incarnation creates a new generation.
public final class V2ActorServiceQualification: Sendable {
    public struct Snapshot: Sendable {
        public let generation: UUID
        public let validUntil: ContinuousClock.Instant
    }
    public enum ConfigurationError: Error { case invalidNodeID }
    public let localNodeID: String
    private let proof: Snapshot
    private let revoked = Atomic(false)

    public convenience init(localNodeID: String) throws {
        try self.init(localNodeID: localNodeID, validUntil: .now + .seconds(3_153_600_000))
    }
    package init(localNodeID: String, validUntil: ContinuousClock.Instant) throws {
        guard !localNodeID.isEmpty, localNodeID.utf8.count <= 128 else { throw ConfigurationError.invalidNodeID }
        self.localNodeID = localNodeID
        proof = Snapshot(generation: UUID(), validUntil: validUntil)
    }
    public static func standalone() -> V2ActorServiceQualification { try! .init(localNodeID: "standalone") }
    public func snapshot() -> Snapshot? {
        !revoked.load(ordering: .acquiring) && proof.validUntil > .now ? proof : nil
    }
    public func revoke() { revoked.store(true, ordering: .releasing) }
}
