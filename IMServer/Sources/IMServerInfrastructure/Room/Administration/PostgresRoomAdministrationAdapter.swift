import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore

/// Owner-bound PostgreSQL adapter. Each operation store checks the precise
/// activation token in its transaction before replay or mutation.
struct PostgresRoomAdministrationAdapter: Sendable {
    private let invitationSecretIssuer: GroupInviteSecretIssuer
    private let invitationIdentities: any GroupInvitationIdentityReading
    private let database: any Database
    private let token: RoomActivationToken
    private let capacityProfile: CapacityProfile
    private let capabilities: PostgresGroupCapabilitiesStore
    private let moderation: PostgresModerationStore
    private let personalPreferences: PostgresConversationCapabilitiesStore
    private let presentation: PostgresProfilePresentationStore
    private let makeEventID: @Sendable () throws -> EventID
    private let now: @Sendable () -> Date
    private let permissionCommit: RoomPermissionCommit?

    init(
        database: any Database,
        invitationSecretIssuer: GroupInviteSecretIssuer,
        invitationIdentities: any GroupInvitationIdentityReading,
        token: RoomActivationToken,
        capacityProfile: CapacityProfile,
        makeEventID: @escaping @Sendable () throws -> EventID = { try EventID(UUID().uuidString) },
        now: @escaping @Sendable () -> Date = Date.init,
        permissionCommit: RoomPermissionCommit? = nil
    ) throws {
        let scope = try RoomActivationWriteScope(tokens: [token])
        self.personalPreferences = .init(database:database,activationScope:scope)
        self.invitationSecretIssuer = invitationSecretIssuer
        self.invitationIdentities = invitationIdentities
        self.database = database
        self.token = token
        self.capacityProfile = capacityProfile
        self.capabilities = .init(database: database, activationScope: scope)
        self.moderation = PostgresModerationStore(database: database, activationScope: scope).usingPermissionCommit(permissionCommit)
        self.presentation = .init(database: database, activationScope: scope,
            nicknameCapacityProfile: capacityProfile, makeEventID: makeEventID, now: now)
        self.makeEventID = makeEventID
        self.now = now
        self.permissionCommit = permissionCommit
    }

    private func invitationStore(_ intent: GroupInvitationOperationIntent) throws -> PostgresGroupInvitationOperationStore {
        let invite: GroupInviteID?
        switch intent.action { case .submit(let id,_,_), .revoke(let id,_): invite = id; default: invite = nil }
        return try PostgresGroupInvitationOperationStore(database:database,activationToken:token,identities:invitationIdentities,issuer:invitationSecretIssuer,policy:.standard,capacity:capacityProfile,inviteID:invite).usingPermissionCommit(permissionCommit)
    }

    private func requireRoom(_ roomID: RoomID) throws {
        guard token.roomID == roomID else { throw RoomActorStateError.activationChanged }
    }

    /// 用户通道绝不接受可信安全服务分支，即使它来自有效信封。
    public func executeUser(_ command: RoomAdministrationCommand) async throws -> RoomAdministrationResult {
        try requireRoom(command.roomID)
        switch command {
        case .groupInvitationAdmit(let request):
            return .groupInvitationAdmission(try await invitationStore(request).admit(request,now:now()))
        case .groupInvitationSubmit(let request):
            return .groupInvitationRecovery(try await invitationStore(request.command.intent).submit(request,now:now()))
        case .groupInvitationRecover(let request):
            return .groupInvitationRecovery(try await invitationStore(request.intent).recover(request,now:now()))
        case .groupCapabilityAdmit(let intent):
            return .groupCapabilityAdmission(try await PostgresGroupCapabilityOperationStore(database:database,clock:now).admit(intent,token:token))
        case .groupCapabilitySubmit(let command):
            return .groupCapabilityRecovery(try await PostgresGroupCapabilityOperationStore(database:database,clock:now).usingPermissionCommit(permissionCommit).submit(command,token:token,capacityProfile:capacityProfile,eventID:makeEventID()))
        case .groupCapabilityRecover(let request):
            return .groupCapabilityRecovery(try await PostgresGroupCapabilityOperationStore(database:database,clock:now).recover(request,token:token))
        case .membershipAdmission, .membershipSubmit, .membershipRecovery:
            throw RoomCallFailure.notAccepted(.invalidRequest)
        case .messageModerationAdmission(let intent):
            return .messageModerationAdmission(try await PostgresMessageModerationOperationStore(database:database,clock:now).admit(intent,token:token))
        case .messageModerationSubmit(let command):
            return .messageModerationRecovery(try await PostgresMessageModerationOperationStore(database:database,clock:now).submit(command,token:token,capacityProfile:capacityProfile,eventID:makeEventID()))
        case .messageModerationRecovery(let request):
            return .messageModerationRecovery(try await PostgresMessageModerationOperationStore(database:database,clock:now).recover(request,token:token))
        case .memberAdministrationAdmission(let intent):
            return .memberAdministrationAdmission(try await PostgresMemberAdministrationStore(database:database,clock:now).admit(intent,token:token))
        case .memberAdministrationSubmit(let command):
            return .memberAdministrationRecovery(try await PostgresMemberAdministrationStore(database:database,clock:now).usingPermissionCommit(permissionCommit).submit(command,token:token,capacityProfile:capacityProfile,eventID:makeEventID()))
        case .memberAdministrationRecovery(let request):
            return .memberAdministrationRecovery(try await PostgresMemberAdministrationStore(database:database,clock:now).recover(request,token:token))
        case .conversationState(let request):
            do { return .personalPreference(try await personalPreferences.setConversationState(actorUserID:request.actorUserID,command:request.command,now:now())) }
            catch ConversationCapabilitiesStoreError.operationPayloadMismatch { return .personalPreferenceFingerprintConflict }
        case .personalPreferenceRecovery(let request):
            return .personalPreferenceRecovery(try await personalPreferences.recover(actorUserID:request.actorUserID,request:request.request,now:now()))
        case .groupAvatarRecovery(let request):
            return .groupAvatarRecovery(try await capabilities.recoverAvatar(actorUserID: request.actorUserID, request: request.request))
        case .groupAvatar(let request):
            return .groupAvatar(.init(try await capabilities.setAvatar(actorUserID: request.actorUserID,
                command: request.command, capacityProfile: capacityProfile, eventID: makeEventID(), now: now())))
        case .trustedSafety:
            throw ActorAdministrationWireError.trustedActionOnUserLane
        case .groupNickname(let request):
            return .groupNickname(try await presentation.updateOwnGroupNickname(request.command))
        case .groupNicknameRecovery(let request):
            return .groupNicknameRecovery(try await presentation.recoverGroupNickname(request))
        }
    }

    /// Cluster 的服务角色检查必须独立于线路数据提供此权限。
    public func executeTrustedSafety(
        _ request: ActorTrustedSafetyWire,
        authority: ActorTrustedSafetyAuthority
    ) async throws -> RoomAdministrationResult {
        try requireRoom(request.roomID)
        let trusted = try request.trustedModeration()
        let domain = try ModerationCommand(
            roomID: trusted.roomID, actorUserID: authority.safetyActorUserID,
            operationID: trusted.operationID, action: trusted.action,
            messageID: trusted.messageID,
            expectedMessageRevision: trusted.expectedMessageRevision,
            reasonCode: trusted.reasonCode
        )
        let outcome = try await moderation.applyTrustedSafety(
            command: domain, capacityProfile: capacityProfile,
            eventID: makeEventID(), now: now()
        )
        return .trustedSafety(.init(outcome))
    }

    public func execute(_ query: RoomAdministrationQuery) async throws -> RoomAdministrationResult {
        try requireRoom(query.roomID)
        if case .messageModerationBaseline(let request)=query {
            return .messageModerationBaseline(try await PostgresMessageModerationOperationStore(database:database,clock:now).baseline(request,token:token))
        }
        if case .groupInvitationBaseline(let request) = query {
            let store = try PostgresGroupInvitationOperationStore(database:database,activationToken:token,identities:invitationIdentities,issuer:invitationSecretIssuer,policy:.standard,capacity:capacityProfile)
            return .groupInvitationBaseline(try await store.baseline(roomID:request.roomID,actorUserID:request.actorUserID))
        }
        if case .pinnedBaseline(let request)=query {
            return .pinnedBaseline(try await PostgresGroupCapabilityOperationStore(database:database,clock:now).pinnedBaseline(request,token:token))
        }
        return try await ActorRoomQueryExecutor(database: database)
            .withFencedRead(roomIDs: [query.roomID], tokens: [token]) { transaction in
                switch query {
                case .messageModerationBaseline,.pinnedBaseline,.groupInvitationBaseline: throw RoomCallFailure.outcomeUnknown
                case .ownGroupNickname(let request):
                    return .ownGroupNickname(try await PostgresProfilePresentationStore(database:transaction).ownGroupNicknameSnapshot(actorUserID:request.actorUserID,roomID:request.roomID))
                case .groupNicknames(let request):
                    try request.validateForDomain()
                    let page = try await PostgresProfilePresentationStore(database: transaction, now: now)
                        .groupNicknames(actorUserID: request.actorUserID, roomID: request.roomID,
                            afterUserID: request.afterUserID, limit: request.limit)
                    return .groupNicknames(.init(page))
                }
        }
    }
}

extension PostgresRoomAdministrationAdapter: RoomAdministrationStoring {}

extension PostgresRoomAdministrationAdapter: RoomMembershipOperationPersisting {
    func admitMembership(_ intent: MembershipIntent,
                         snapshot: MembershipIdentitySnapshot) async throws -> MembershipAdmissionResult {
        try await PostgresMembershipOperationStore(database: database, clock: now)
            .admit(intent, identitySnapshot: snapshot, token: token)
    }

    func submitMembership(_ command: MembershipOperationCommand,
                          snapshot: MembershipIdentitySnapshot) async throws -> MembershipRecoveryResult {
        try await PostgresMembershipOperationStore(database: database, clock: now).usingPermissionCommit(permissionCommit)
            .submit(command, token: token, capacityProfile: capacityProfile,
                    eventID: makeEventID(), identitySnapshot: snapshot)
    }

    func recoverMembership(_ request: MembershipRecoveryRequest) async throws -> MembershipRecoveryResult {
        try await PostgresMembershipOperationStore(database: database, clock: now)
            .recover(request, token: token)
    }
}

public extension RoomAdministrationDomainExecutor {
    init(database: any Database,
         invitationSecretIssuer: GroupInviteSecretIssuer,
         invitationIdentities: any GroupInvitationIdentityReading,
         token: RoomActivationToken,
         capacityProfile: CapacityProfile,
         membershipIdentities: any MembershipIdentitySnapshotValidating,
         makeEventID: @escaping @Sendable () throws -> EventID = { try EventID(UUID().uuidString) },
         now: @escaping @Sendable () -> Date = Date.init) throws {
        try self.init(database: database, invitationSecretIssuer: invitationSecretIssuer,
            invitationIdentities: invitationIdentities, token: token, capacityProfile: capacityProfile,
            membershipIdentities: membershipIdentities, permissionCommit: nil, makeEventID: makeEventID, now: now)
    }
}

package extension RoomAdministrationDomainExecutor {
    init(database: any Database,
         invitationSecretIssuer: GroupInviteSecretIssuer,
         invitationIdentities: any GroupInvitationIdentityReading,
         token: RoomActivationToken, capacityProfile: CapacityProfile,
         membershipIdentities: any MembershipIdentitySnapshotValidating,
         permissionCommit: RoomPermissionCommit?,
         makeEventID: @escaping @Sendable () throws -> EventID = { try EventID(UUID().uuidString) },
         now: @escaping @Sendable () -> Date = Date.init) throws {
        let adapter = try PostgresRoomAdministrationAdapter(
            database: database, invitationSecretIssuer: invitationSecretIssuer,
            invitationIdentities: invitationIdentities, token: token,
            capacityProfile: capacityProfile, makeEventID: makeEventID, now: now, permissionCommit: permissionCommit)
        self.init(token: token, store: adapter, membership: adapter,
                  membershipIdentities: membershipIdentities)
    }
}
