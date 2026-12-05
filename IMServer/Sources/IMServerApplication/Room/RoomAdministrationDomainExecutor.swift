import IMServerContracts
import IMActorContracts
import IMCore

public struct RoomAdministrationDomainExecutor: Sendable {
    private let token: RoomActivationToken
    private let store: any RoomAdministrationStoring
    private let membership: any RoomMembershipOperationPersisting
    private let membershipIdentities: any MembershipIdentitySnapshotValidating

    package init(token: RoomActivationToken, store: any RoomAdministrationStoring,
         membership: any RoomMembershipOperationPersisting,
         membershipIdentities: any MembershipIdentitySnapshotValidating) {
        self.token = token
        self.store = store
        self.membership = membership
        self.membershipIdentities = membershipIdentities
    }

    public func executeUser(_ command: RoomAdministrationCommand) async throws -> RoomAdministrationResult {
        try requireRoom(command.roomID)
        if case .trustedSafety = command {
            throw ActorAdministrationWireError.trustedActionOnUserLane
        }
        switch command {
        case .membershipAdmission(let intent):
            let snapshot = try await membershipIdentities.snapshot(actorUserID: intent.actorUserID,
                targetUserID: intent.targetUserID)
            return .membershipAdmission(try await membership.admitMembership(intent, snapshot: snapshot))
        case .membershipSubmit(let value):
            let original = try await membership.recoverMembership(.init(identity: value.identity,
                fingerprint: value.fingerprint, action: .query))
            if original != .unresolved { return .membershipRecovery(original) }
            let snapshot = try await membershipIdentities.snapshot(actorUserID: value.intent.actorUserID,
                targetUserID: value.intent.targetUserID)
            return .membershipRecovery(try await membership.submitMembership(value, snapshot: snapshot))
        case .membershipRecovery(let request):
            return .membershipRecovery(try await membership.recoverMembership(request))
        default:
            break
        }
        return try await store.executeUser(command)
    }

    public func executeTrustedSafety(_ request: ActorTrustedSafetyWire,
                                     authority: ActorTrustedSafetyAuthority) async throws -> RoomAdministrationResult {
        try requireRoom(request.roomID)
        return try await store.executeTrustedSafety(request, authority: authority)
    }

    public func execute(_ query: RoomAdministrationQuery) async throws -> RoomAdministrationResult {
        try requireRoom(query.roomID)
        return try await store.execute(query)
    }

    private func requireRoom(_ roomID: RoomID) throws {
        guard token.roomID == roomID else { throw RoomActorStateError.activationChanged }
    }
}
