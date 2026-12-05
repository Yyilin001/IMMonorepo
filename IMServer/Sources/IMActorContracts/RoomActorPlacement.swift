import Foundation
import IMCore

/// Fixed partition placement is independent of the room's database owner.
/// A grant has no wall-clock expiry and is never refreshed per room.
public struct RoomActorPlacementGrant: Equatable, Sendable {
    public static let maximumEpoch = UInt64(Int64.max) >> 32
    public let host: ActorHostIdentity
    public let epoch: UInt64
    public init(host: ActorHostIdentity, epoch: UInt64) throws {
        guard epoch > 0, epoch <= Self.maximumEpoch else { throw ActorContractError.invalidEpoch }
        self.host = host; self.epoch = epoch
    }
    /// Placement epoch dominates the process-local monotonically increasing
    /// activation counter. Reopening a room cannot revive a previous reference.
    public func activationEpoch(counter: UInt32) throws -> ActorEpoch {
        guard counter > 0 else { throw ActorContractError.invalidEpoch }
        return try .init(Int64((epoch << 32) | UInt64(counter)))
    }
    public func matches(_ token: RoomActivationToken) -> Bool {
        host == token.host && UInt64(token.activationEpoch.rawValue) >> 32 == epoch &&
            UInt64(token.activationEpoch.rawValue) & UInt64(UInt32.max) != 0
    }
}

/// Synchronous immutable snapshot access only. Implementations never perform
/// database/network work here; lifecycle owns loading committed control state.
public protocol RoomActorPlacementRouting: Sendable {
    /// Non-nil only if every issued placement remains valid for this entire service qualification.
    var sharedAdmissionQualification: ActorServiceQualification? { get }
    func grant(roomID: RoomID, owner: RoomDataOwner) throws -> RoomActorPlacementGrant
    /// Capture the room's partition once; warm calls only compare current owner.
    func admission(for token: RoomActivationToken) throws -> @Sendable () -> Bool
}

public extension RoomActorPlacementRouting {
    var sharedAdmissionQualification: ActorServiceQualification? { nil }
}
