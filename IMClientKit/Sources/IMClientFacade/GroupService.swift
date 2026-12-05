import Foundation
import IMCore
import IMClientRuntime

/// Account-owned group directory, management queries and durable commands.
/// Confirmation windows/revisions retain the existing domain validation and recovery identity.
public final class GroupService: Sendable, ClientGroupInvitationManaging, ClientMembershipDirectoryTransport {
    public let accountID: UserID
    public let creation: GroupCreationService
    public let membership: GroupMembershipService
    public let capabilities: GroupCapabilityService
    public let invitations: GroupInvitationService
    public let administration: GroupAdministrationService
    private let store: GRDBLocalSyncStore
    private let transport: any ClientMembershipDirectoryTransport
    private let invitationReader: any ClientGroupInvitationManaging
    private let lifetime: DirectoryLifetime
    public init(accountID: UserID, store: GRDBLocalSyncStore,
                transport: any ClientMembershipDirectoryTransport, invitationReader: any ClientGroupInvitationManaging,
                creation: GroupCreationOperationService, membership: MembershipOperationService,
                capabilities: GroupCapabilityOperationService, invitations: InvitationOperationService,
                administration: MemberAdministrationOperationService,
                closeQueries: @escaping @Sendable () async -> Void = {}) {
        lifetime = .init(onClose: closeQueries)
        self.accountID = accountID; self.store = store; self.transport = transport; self.invitationReader = invitationReader
        self.creation = .init(service: creation, lifetime: lifetime)
        self.membership = .init(service: membership, lifetime: lifetime)
        self.capabilities = .init(service: capabilities, lifetime: lifetime)
        self.invitations = .init(service: invitations, lifetime: lifetime)
        self.administration = .init(service: administration, lifetime: lifetime)
    }
    public func page(matching query: String = "", after cursor: ClientGroupDirectoryCursor? = nil, limit: Int = 50) async throws -> ClientGroupDirectoryPage {
        try await lifetime.run { [store] in try await store.groupDirectoryPage(matching: query, after: cursor, limit: limit) }
    }
    public func listRoomMembers(roomID: RoomID, cursor: String?, pageSize: Int) async throws -> ClientRoomMembersPage {
        try await lifetime.run { [store, transport] in
            guard (1...100).contains(pageSize), try await store.roomAllowsLocalRead(roomID: roomID) else { throw DirectoryServiceError.invalidInput }
            let page = try await transport.listRoomMembers(roomID: roomID, cursor: cursor, pageSize: pageSize)
            guard page.roomID == roomID, page.nextCursor == nil || page.nextCursor != cursor,
                  try await store.roomAllowsLocalRead(roomID: roomID) else { throw DirectoryServiceError.invalidInput }
            return page
        }
    }
    public func announcement(in room: RoomID) async throws -> ClientGroupAnnouncement? {
        try await lifetime.run { [store] in try await store.groupAnnouncement(roomID: room) }
    }
    public func rolePolicy(in room: RoomID) async throws -> ClientGroupRolePolicyState {
        try await lifetime.run { [store] in try await store.groupRolePolicyState(roomID: room) }
    }
    public func retryRolePolicy(in room: RoomID) async throws -> ClientGroupRolePolicyState {
        try await lifetime.run { [store] in
            _ = try await store.resumeRolePolicyBaseline(roomID: room)
            return try await store.groupRolePolicyState(roomID: room)
        }
    }
    public func activeInvites(roomID: RoomID) async throws -> [GroupInviteLink] {
        try await lifetime.run { [invitationReader] in try await invitationReader.activeInvites(roomID: roomID) }
    }
    public func preview(secret: GroupInviteSecret) async throws -> GroupInvitePreview {
        try await lifetime.run { [invitationReader] in try await invitationReader.preview(secret: secret) }
    }
    public func pendingRequests(roomID: RoomID, cursor: String?, pageSize: Int) async throws -> ClientGroupJoinRequestPage {
        try await lifetime.run { [invitationReader] in try await invitationReader.pendingRequests(roomID: roomID, cursor: cursor, pageSize: pageSize) }
    }
    public func handlers() -> [OperationWorkDispatcher.Handler] {
        [.init(kind: .groupRoom) { [creation] in try await creation.execute($0) },
         .init(kind: .membership) { [membership] in try await membership.execute($0) }]
        + [OperationKind.pinnedMessage, .groupAnnouncement, .groupPermission, .groupRole, .groupOwnership, .groupDissolution].map { kind in
            .init(kind: kind) { [capabilities] in try await capabilities.execute($0) }
        } + [OperationKind.groupInvite, .groupJoinRequest, .groupJoinDecision].map { kind in
            .init(kind: kind) { [invitations] in try await invitations.execute($0) }
        } + [OperationKind.memberMute, .moderatedMemberRemoval].map { kind in
            .init(kind: kind) { [administration] in try await administration.execute($0) }
        }
    }
    public func close() async { await lifetime.close() }
}
