@testable import IMServerApplication
@testable import IMServerContracts
import FluentPostgresDriver
import Foundation
import IMActorContracts
import IMCore
@testable import IMServer
@testable import IMServerInfrastructure
import Testing

@Suite("actor administration executor")
struct ActorAdministrationExecutorTests {
    private struct IdentityReader: MembershipIdentitySnapshotValidating {
        func snapshot(actorUserID: UserID, targetUserID: UserID) async throws -> MembershipIdentitySnapshot {
            .init(actorUserID: actorUserID, targetUserID: targetUserID,
                  actorIsActive: true, targetIsActive: true)
        }
    }

    @Test func commandIsBoundToGrantedRoomAndTrustedLaneIsClosed() async throws {
        let resources = makeDatabaseTestResources()
        resources.databases.use(try .postgres(url: "postgres://invalid:invalid@127.0.0.1:1/unreachable", maxConnectionsPerEventLoop: 1), as: .psql, isDefault: true)
        let room = RoomID(uuid: UUID()), otherRoom = RoomID(uuid: UUID())
        let actor = UserID(uuid: UUID())
        let token = RoomActivationToken(roomID: room,
            owner: try .init(shardID: "owner", epoch: 0), activationEpoch: try .init(1),
            host: .init(hostID: try .init("host"), incarnationID: UUID()))
        let profile = try CapacityProfile(id: "standard", limits: .init(maxEligibleMembers: 10,
            maxCommandsPerWindow: 10, retryAfterSeconds: 3))
        let executor = try RoomAdministrationDomainExecutor(database: resources.database(.psql), invitationSecretIssuer: try .init(rawKey: Data(repeating: 0x73, count: 32)), invitationIdentities: PostgresGroupInvitationIdentityReader(database: resources.database(.psql)),
            token: token, capacityProfile: profile, membershipIdentities: IdentityReader())
        let foreign = RoomAdministrationCommand.groupNickname(.init(roomID: otherRoom,
            actorUserID: actor, operationID: .init(uuid: UUID()), expectedRevision: nil, nickname: "Alice"))
        await #expect(throws: RoomActorStateError.activationChanged) {
            _ = try await executor.executeUser(foreign)
        }
        let trusted = RoomAdministrationCommand.trustedSafety(.init(roomID: room,
            operationID: .init(uuid: UUID()), action: .freezeRoom,
            messageID: nil, expectedMessageRevision: nil, reasonCode: "review"))
        await #expect(throws: ActorAdministrationWireError.trustedActionOnUserLane) {
            _ = try await executor.executeUser(trusted)
        }
        let query = RoomAdministrationQuery.groupNicknames(.init(roomID: otherRoom,
            actorUserID: actor, afterUserID: nil, limit: 10))
        await #expect(throws: RoomActorStateError.activationChanged) {
            _ = try await executor.execute(query)
        }
        try await resources.shutdown()
    }

    @Test func typedFailuresRoundTripWithoutStringFallback() throws {
        let failures: [ActorAdministrationFailureWire] = [
            .membership(.targetUnavailable), .groupCapability(.messageWithdrawn),
            .moderation(.actorNotAuthorized), .profile(.revisionConflict(current: 3)),
            .input(.invalidReasonCode)
        ]
        for failure in failures {
            let decoded = try JSONDecoder().decode(ActorAdministrationFailureWire.self,
                from: JSONEncoder().encode(failure))
            #expect(decoded == failure)
            let domain = try decoded.domainError()
            #expect(ActorAdministrationFailureWire(domainError: domain) == failure)
        }
        #expect(ActorAdministrationFailureWire(domainError: CancellationError()) == nil)
        #expect(ActorAdministrationFailureWire(domainError: RoomTransactionOutcomeUnknown()) == nil)
        #expect(ActorAdministrationFailureWire(domainError: RoomActorStateError.outcomeUnknown) == nil)
        #expect(ActorAdministrationFailureWire(domainError: RoomActorStateError.activationChanged) == nil)
        #expect(ActorAdministrationFailureWire(domainError: RoomOwnerFenceError.ownerChanged) == nil)
        #expect(throws: RevisionValidationError.outOfRange) {
            _ = try ActorAdministrationFailureWire.profile(.revisionConflict(current: UInt64.max)).domainError()
        }
    }
}
