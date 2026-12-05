import Foundation
import IMClientKit
import IMCore
import XCTest

extension IMAppRoomRecoveryScaleTests {
    func verifyJoinAfterDirectory(connection: TLSFrameConnection, coordinator: RealtimeSessionCoordinator,
                                 account: LocalE2EAccountCredentials, store: GRDBLocalSyncStore,
                                 owner: LocalE2EAccountCredentials, ownerTransport: ProtobufSyncTransport, roomID: RoomID) async throws {
        await coordinator.disconnect()
        let members = try await ownerTransport.listRoomMembers(roomID: roomID, cursor: nil, pageSize: 10)
        let removed = try await owner.changeMembership(roomID: roomID,
            operationID: .init(UUID().uuidString.lowercased()), targetUserID: account.userID,
            action: .remove, expectedMembershipRevision: members.membershipRevision)
        _ = try await owner.sendMessage(roomID: roomID, clientMessageID: .init(UUID().uuidString.lowercased()),
            text: "directory-join-gap", media: [], mentions: [])
        try await runDirectoryJoin(connection: connection, coordinator: coordinator, account: account,
            store: store, owner: owner, roomID: roomID, membershipRevision: removed.membershipRevision)
        print("IM_TLS_ROOM_DIRECTORY_JOIN_PASSED")
    }

    func verifyUnknownJoinAfterDirectory(connection: TLSFrameConnection, coordinator: RealtimeSessionCoordinator,
                                        account: LocalE2EAccountCredentials, store: GRDBLocalSyncStore,
                                        owner: LocalE2EAccountCredentials, ownerTransport: ProtobufSyncTransport) async throws {
        await coordinator.disconnect()
        let operation = try GroupRoomOperationID(UUID().uuidString.lowercased())
        // An owner-only room has never granted this viewer membership.
        let roomID = try await owner.createGroup(operationID: operation, title: "Unknown directory join", members: [])
        let members = try await ownerTransport.listRoomMembers(roomID: roomID, cursor: nil, pageSize: 10)
        _ = try await owner.sendMessage(roomID: roomID, clientMessageID: .init(UUID().uuidString.lowercased()),
            text: "directory-join-gap", media: [], mentions: [])
        let existingAccess = try await store.groupEventAccess(roomID: roomID)
        let existingMessages = try await store.messages(in: roomID)
        XCTAssertNil(existingAccess)
        XCTAssertTrue(existingMessages.isEmpty)
        try await runDirectoryJoin(connection: connection, coordinator: coordinator, account: account,
            store: store, owner: owner, roomID: roomID, membershipRevision: members.membershipRevision)
        print("IM_TLS_ROOM_UNKNOWN_DIRECTORY_JOIN_PASSED")
    }

    private func runDirectoryJoin(connection: TLSFrameConnection, coordinator: RealtimeSessionCoordinator,
                                  account: LocalE2EAccountCredentials, store: GRDBLocalSyncStore,
                                  owner: LocalE2EAccountCredentials, roomID: RoomID, membershipRevision: UInt64) async throws {
        let session = try await coordinator.connect()
        let transport = ProtobufSyncTransport(wire: connection, protocolVersion: session.protocolVersion)
        let personal = SyncEngine(transport: transport, store: store, capabilityProfile: session.capabilityProfile)
        try await synchronizeInitialState(personal)
        print("IM_DIRECTORY_JOIN_PERSONAL_READY room=\(roomID.rawValue)")
        let race = RecoveryDirectoryJoinTransport(transport: transport, owner: owner, roomID: roomID,
            userID: account.userID, membershipRevision: membershipRevision)
        let engine = RoomRecoveryEngine(transport: race, latestVisible: transport, store: store,
            groupEvents: GroupEventSyncEngine(transport: transport, store: store))
        let runner = RoomRecoveryRunner(engine: engine, source: connection, personalSync: personal,
            integrityInterval: { 3600 })
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                do { try await runner.run(userID: account.userID); return false }
                catch {
                    let cursor = try await store.groupEventCursor(roomID: roomID)
                    let access = try await store.groupEventAccess(roomID: roomID)
                    let messages = try await store.messages(in: roomID)
                    print("IM_DIRECTORY_JOIN_RUNNER_FAILED error=\(error) cursor=\(cursor) authorized=\(String(describing: access?.isAuthorized)) texts=\(messages.map(\.text))")
                    throw error
                }
            }
            group.addTask {
                let deadline = ContinuousClock.now.advanced(by: .seconds(120))
                while ContinuousClock.now < deadline {
                    if let head = await race.finalHead, await engine.phase == .live {
                        let messages = try await store.messages(in: roomID)
                        guard !messages.contains(where: { $0.text == "directory-join-gap" }) else {
                            throw RealtimeTransportError.unexpectedResponse
                        }
                        if messages.contains(where: { $0.text == "directory-join-visible" }),
                           try await store.groupEventCursor(roomID: roomID) == head,
                           try await store.groupEventAccess(roomID: roomID)?.isAuthorized == true {
                            return true
                        }
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let phase = await engine.phase
                let head = await race.finalHead
                let cursor = try await store.groupEventCursor(roomID: roomID)
                let access = try await store.groupEventAccess(roomID: roomID)
                print("IM_DIRECTORY_JOIN_TIMEOUT phase=\(phase) head=\(String(describing: head)) cursor=\(cursor) authorized=\(String(describing: access?.isAuthorized))")
                throw RealtimeTransportError.unexpectedResponse
            }
            defer { group.cancelAll() }
            guard try await group.next() == true else { throw RealtimeTransportError.unexpectedResponse }
        }

    }
}

/// Adds membership only after the real terminal directory response was captured.
/// Returning that unchanged response ensures pagination cannot discover the join.
private actor RecoveryDirectoryJoinTransport: ClientRoomRecoveryTransport {
    let transport: ProtobufSyncTransport
    let owner: LocalE2EAccountCredentials
    let roomID: RoomID
    let userID: UserID
    let membershipRevision: UInt64
    private var started = false
    private(set) var finalHead: UInt64?
    init(transport: ProtobufSyncTransport, owner: LocalE2EAccountCredentials, roomID: RoomID,
         userID: UserID, membershipRevision: UInt64) {
        self.transport = transport; self.owner = owner; self.roomID = roomID
        self.userID = userID; self.membershipRevision = membershipRevision
    }
    func startAccountRoomChanges() async throws -> UUID { try await transport.startAccountRoomChanges() }
    func roomSyncStates(roomIDs: [RoomID]) async throws -> [RoomID: ClientRoomStateResult] {
        try await transport.roomSyncStates(roomIDs: roomIDs)
    }
    func userRoomDirectory(cursor: String?, pageSize: Int) async throws -> ClientUserRoomPage {
        let page = try await transport.userRoomDirectory(cursor: cursor, pageSize: pageSize)
        guard !started else { return page }
        guard !page.rooms.contains(where: { $0.roomID == roomID }) else {
            throw RealtimeTransportError.unexpectedResponse
        }
        guard page.nextCursor == nil else { return page }
        started = true
        print("IM_DIRECTORY_JOIN_TERMINAL_CAPTURED room=\(roomID.rawValue)")
        _ = try await owner.changeMembership(roomID: roomID,
            operationID: .init(UUID().uuidString.lowercased()), targetUserID: userID,
            action: .add, expectedMembershipRevision: membershipRevision)
        print("IM_DIRECTORY_JOIN_MEMBERSHIP_COMMITTED")
        let accepted = try await owner.sendMessage(roomID: roomID,
            clientMessageID: .init(UUID().uuidString.lowercased()), text: "directory-join-visible", media: [], mentions: [])
        finalHead = accepted.roomSequence
        print("IM_DIRECTORY_JOIN_MESSAGE_COMMITTED head=\(accepted.roomSequence)")
        return page
    }
}
