@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("Room directory domain mapping")
struct ActorRoomDirectoryMapperTests {
    @Test("membership identity, actor role, cursor, role baseline and user-room topology survive")
    func fullFields() throws {
        let room = try RoomID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let user = try UserID("user-1")
        let identity = try PublicIdentity(userID: user, handle: PublicHandle("member_1"),
            displayName: "Member One", accountKind: .regular)
        let member = RoomMembershipDirectoryEntry(userID: user, role: .admin,
                                                     publicIdentity: identity)
        let page = RoomMembershipDirectoryPage(roomID: room, membershipRevision: 5,
            actorRole: .owner, entries: [member], nextCursor: "next")
        let pageWire = ActorMembershipDirectoryPageWire(page)
        #expect(try pageWire.domainValue() == page)
        #expect(try JSONDecoder().decode(ActorMembershipDirectoryPageWire.self,
            from: JSONEncoder().encode(pageWire)) == pageWire)
        let baseline = try GroupRolePolicyBaseline(roomID: room, permissionRevision: 7,
            membershipRevision: 5, roomSequence: 11,
            adminPermissions: [.sendMessages, .inviteMembers],
            memberPermissions: [.sendMessages])
        let baselineWire = ActorRoleBaselineWire(baseline)
        #expect(try baselineWire.domainValue() == baseline)
        #expect(try JSONDecoder().decode(ActorRoleBaselineWire.self,
            from: JSONEncoder().encode(baselineWire)) == baselineWire)
        let entry = try UserRoomDirectoryEntry(roomID: room, roomKind: .group,
            viewerMembershipRevision: 5, ownerEpoch: 0)
        let coordinatorPage = UserRoomDirectoryPage(rooms: [entry],
            nextCursor: "next-topology", topologyGeneration: "generation-1")
        let coordinatorWire = ActorUserRoomDirectoryPageWire(coordinatorPage)
        let restored = try coordinatorWire.domainValue()
        #expect(restored.rooms == coordinatorPage.rooms)
        #expect(restored.nextCursor == coordinatorPage.nextCursor)
        #expect(restored.topologyGeneration == coordinatorPage.topologyGeneration)
        let slice = UserRoomDirectorySlice(entries: [entry], scannedThrough: room, hasMore: true)
        let sliceWire = ActorUserRoomDirectorySliceWire(slice)
        let restoredSlice = try sliceWire.domainValue()
        #expect(restoredSlice.entries == slice.entries)
        #expect(restoredSlice.scannedThrough == room)
        #expect(restoredSlice.hasMore)
    }

    @Test("malformed public identity, duplicate permissions and versions fail safely")
    func invalid() throws {
        let room = try RoomID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let user = try UserID("user-1")
        let other = try UserID("user-2")
        let identity = ActorPublicIdentityWire(userID: other, handle: "member_2",
            displayName: "Member", accountKind: .regular)
        let entry = ActorMembershipDirectoryEntryWire(userID: user, role: .member,
            publicIdentity: identity)
        #expect(throws: ActorRoomDirectoryWireError.invalidIdentity) {
            try entry.domainValue()
        }
        let page = ActorMembershipDirectoryPageWire(roomID: room,
            membershipRevision: UInt64(Int64.max) + 1, actorRole: .owner,
            entries: [], nextCursor: nil)
        #expect(throws: RoomMembershipDirectoryError.corruptPersistenceState) {
            try page.domainValue()
        }
        let baseline = ActorRoleBaselineWire(roomID: room, permissionRevision: 1,
            membershipRevision: 0, roomSequence: 0,
            adminPermissions: [.sendMessages, .sendMessages], memberPermissions: [])
        #expect(throws: ActorRoomDirectoryWireError.invalidPage) {
            try baseline.domainValue()
        }
        let invalidEntry = ActorUserRoomDirectoryEntryWire(roomID: room, roomKind: .direct,
            viewerMembershipRevision: UInt64(Int64.max) + 1, ownerEpoch: 0)
        #expect(throws: RoomRecoveryReadError.corruptPersistence) {
            try invalidEntry.domainValue()
        }
        let missingProgress = ActorUserRoomDirectorySliceWire(entries: [],
            scannedThrough: nil, hasMore: true)
        #expect(throws: ActorRoomDirectoryWireError.invalidPage) {
            try missingProgress.domainValue()
        }
    }
}

@Suite("Room directory error mapping")
struct ActorRoomDirectoryErrorMapperTests {
    @Test("revision conflict and membership or baseline failures remain distinct")
    func failures() throws {
        let conflict = RoomMembershipDirectoryError.revisionConflict(currentRevision: 7)
        let wire = ActorMembershipDirectoryErrorWire(conflict)
        #expect(wire.domainValue() == conflict)
        #expect(try JSONDecoder().decode(RoomDirectoryResult.self,
            from: JSONEncoder().encode(RoomDirectoryResult.membershipFailure(wire)))
            == .membershipFailure(wire))
        let baseline = ActorRoleBaselineErrorWire(GroupRolePolicyBaselineError.actorNotMember)
        #expect(baseline.domainValue() == .actorNotMember)
        #expect(try JSONDecoder().decode(RoomDirectoryResult.self,
            from: JSONEncoder().encode(RoomDirectoryResult.roleBaselineFailure(baseline)))
            == .roleBaselineFailure(baseline))
    }
}
