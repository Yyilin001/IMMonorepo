import Foundation
import IMActorContracts
import IMCore

/// A store-bound preparation capability. The captured executor retains the
/// exact store, commands and activation; preparation alone grants no write
/// authority. Concrete persistence handles stay below the application boundary.
/// Preparation must not accept a message or persist its receipt; those effects
/// begin only when the returned capability executes.
public struct PreparedRoomSendOperationBatch: Sendable {
    private let operation: @Sendable () async throws -> [RoomMessagingResult]

    package init(operation: @escaping @Sendable () async throws -> [RoomMessagingResult]) {
        self.operation = operation
    }

    package func execute() async throws -> [RoomMessagingResult] {
        try await operation()
    }
}

// Each activation lane receives only the commands it can execute. The concrete
// SQL implementations are assembled by the server activation factory.
package protocol RoomMessagingExecuting: Sendable {
    func execute(_ command: RoomMessagingCommand) async throws -> RoomMessagingResult
    func prepareSendOperationBatch(_ commands: [MessageSendOperationCommand],
                                   deadline: ContinuousClock.Instant) async throws -> PreparedRoomSendOperationBatch
}


package protocol RoomAdministrationExecuting: Sendable {
    func executeUser(_ command: RoomAdministrationCommand) async throws -> RoomAdministrationResult
    func executeTrustedSafety(_ request: ActorTrustedSafetyWire,
                              authority: ActorTrustedSafetyAuthority) async throws -> RoomAdministrationResult
    func execute(_ query: RoomAdministrationQuery) async throws -> RoomAdministrationResult
}

package protocol RoomQueryExecuting: Sendable {
    func log(_ query: RoomLogQuery) async throws -> RoomLogQueryResult
    func directory(_ query: RoomDirectoryQuery) async throws -> RoomDirectoryResult
}

package protocol RoomReceiptQueryExecuting: Sendable {
    func query(_ query: RoomReceiptQuery) async throws -> RoomReceiptResult
}

package protocol RoomMediaAuthorizationExecuting: Sendable {
    func execute(_ query: RoomMediaAuthorizationQuery) async throws -> RoomMediaAuthorizationResult
    func executeProfileVisibilityBatch(_ requests: [ActorProfileVisibilityBatchWire]) async throws -> [RoomMediaAuthorizationResult]
}

/// A complete fenced messaging operation is performed atomically by its store.
package protocol RoomMessagingPersisting: Sendable {
    func execute(_ command: RoomMessagingCommand) async throws -> RoomMessagingResult
    func prepareSendOperationBatch(_ commands: [MessageSendOperationCommand],
                                   deadline: ContinuousClock.Instant?) async throws -> PreparedRoomSendOperationBatch
}


package protocol RoomAdministrationStoring: Sendable {
    func executeUser(_ command: RoomAdministrationCommand) async throws -> RoomAdministrationResult
    func executeTrustedSafety(_ request: ActorTrustedSafetyWire,
                              authority: ActorTrustedSafetyAuthority) async throws -> RoomAdministrationResult
    func execute(_ query: RoomAdministrationQuery) async throws -> RoomAdministrationResult
}

package protocol RoomMembershipOperationPersisting: Sendable {
    func admitMembership(_ intent: MembershipIntent,
                         snapshot: MembershipIdentitySnapshot) async throws -> MembershipAdmissionResult
    func submitMembership(_ command: MembershipOperationCommand,
                          snapshot: MembershipIdentitySnapshot) async throws -> MembershipRecoveryResult
    func recoverMembership(_ request: MembershipRecoveryRequest) async throws -> MembershipRecoveryResult
}

package protocol RoomMediaAuthorizationStoring: Sendable {
    func execute(_ query: RoomMediaAuthorizationQuery) async throws -> RoomMediaAuthorizationResult
    func executeProfileVisibilityBatch(_ requests: [ActorProfileVisibilityBatchWire]) async throws -> [RoomMediaAuthorizationResult]
}

/// Created from the authenticated service lane, never decoded from command data.
public struct ActorTrustedSafetyAuthority: Sendable {
    package let safetyActorUserID: UserID
    package init(safetyActorUserID: UserID) { self.safetyActorUserID = safetyActorUserID }
}

/// An admitted read carries the exact token and both original deadlines.
public struct GrantedRoomReadTurn: Sendable {
    public let token: RoomActivationToken
    public let actorUserID: UserID
    public let batchDeadline: ContinuousClock.Instant
    public let callDeadline: ContinuousClock.Instant

    package init(token: RoomActivationToken, actorUserID: UserID,
         batchDeadline: ContinuousClock.Instant, callDeadline: ContinuousClock.Instant) {
        self.token = token
        self.actorUserID = actorUserID
        self.batchDeadline = batchDeadline
        self.callDeadline = callDeadline
    }
}

public enum HostRoomRecoveryBatchError: Error, Equatable, Sendable {
    case busy
    case oversized
    case deadlineExceeded
    case corruptResult
}
