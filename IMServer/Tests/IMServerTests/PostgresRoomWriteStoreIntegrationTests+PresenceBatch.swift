import Foundation
import IMCore
import SQLKit
import Testing
@testable import IMServerContracts
@testable import IMServerInfrastructure

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("Presence batch isolates complete viewer keys and preserves privacy and lease selection")
    func presenceBatchKeepsViewerAuthorizationAndLeasePrivacy() async throws {
        try await withSeededRoom { database, sql in
            let base = Date(timeIntervalSince1970: 1_750_000_000)
            let peer = UserID(uuid: memberTwoUUID)
            let room = try await DirectRoomOperationTestFixture(database: database,
                capacityProfile: forwardImportTestProfile(), roomShardID: "room-a", roomID: .init(uuid: UUID()),
                now: { base }).openedIdentity(actorUserID: senderID, operationID: .init(uuid: UUID()),
                    targetUserID: peer, firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
            let live = try PostgresLiveActivityStore(database: database)
            let good = PresenceObservationRequest(roomID: room.roomID, viewerUserID: senderID, targetUserID: peer)
            let reverse = PresenceObservationRequest(roomID: room.roomID, viewerUserID: peer, targetUserID: senderID)
            let wrongTarget = PresenceObservationRequest(roomID: room.roomID, viewerUserID: senderID, targetUserID: senderID)
            let outsider = PresenceObservationRequest(roomID: room.roomID, viewerUserID: .init(uuid: UUID()), targetUserID: peer)
            let missing = PresenceObservationRequest(roomID: .init(uuid: UUID()), viewerUserID: senderID, targetUserID: peer)
            let device = UUID(), active = UUID(), suppressed = UUID(), expired = UUID()
            let peerDevice = DeviceID(uuid: device)
            try await sql.raw("INSERT INTO im.auth_devices (user_id,device_id,created_at,last_active_at) VALUES (\(bind:memberTwoUUID),\(bind:device),\(bind:base),\(bind:base))").run()
            for (connection, hidden, expiry) in [(active, false, base.addingTimeInterval(30)),
                (suppressed, true, base.addingTimeInterval(90)), (expired, false, base.addingTimeInterval(-1))] {
                try live.presenceLeases.seedLeaseForTesting(
                    connectionID: connection,
                    userID: peer,
                    deviceID: peerDevice,
                    expiresAt: expiry,
                    updatedAt: base,
                    publicationSuppressed: hidden
                )
            }
            let initial = try await live.presenceBatch([good, reverse, wrongTarget, outsider, missing, good], now: base)
            #expect(initial.count == 5)
            #expect(initial[good] == .observed(.init(roomID: room.roomID, targetUserID: peer, isOnline: true, expiresAt: base.addingTimeInterval(30))))
            #expect(initial[reverse] == .observed(.init(roomID: room.roomID, targetUserID: senderID, isOnline: false, expiresAt: base)))
            #expect(initial[wrongTarget] == .denied(.actorNotMember))
            #expect(initial[outsider] == .denied(.notDirectRoom))
            #expect(initial[missing] == .denied(.notDirectRoom))
            #expect(try await live.presenceBatch([], now: base).isEmpty)
            try await sql.raw("INSERT INTO im.user_blocks (blocker_user_id,blocked_user_id,created_at) VALUES (\(bind:memberTwoUUID),\(bind:senderUUID),\(bind:base))").run()
            let blocked = try await live.presenceBatch([good, reverse], now: base)
            #expect(blocked[good] == .denied(.interactionBlocked))
            #expect(blocked[reverse] == .denied(.interactionBlocked))
            try await sql.raw("DELETE FROM im.user_blocks WHERE blocker_user_id=\(bind:memberTwoUUID) AND blocked_user_id=\(bind:senderUUID)").run()
            try await sql.raw("INSERT INTO im.user_live_activity_preferences (user_id,allows_online_presence,allows_typing_indicators,updated_at) VALUES (\(bind:memberTwoUUID),false,true,\(bind:base))").run()
            live.presenceLeases.updateLeaseExpiryMicrosecondsForTesting(connectionID: active, expiresAtMicroseconds: .max)
            let hidden = try await live.presenceBatch([good], now: base)
            #expect(hidden[good] == .observed(.init(roomID: room.roomID, targetUserID: peer, isOnline: false, expiresAt: base)))
            try await sql.raw("UPDATE im.user_live_activity_preferences SET allows_online_presence=true WHERE user_id=\(bind:memberTwoUUID)").run()
            await #expect(throws: LiveActivityStoreError.corruptPersistenceState) {
                try await live.presenceBatch([good, reverse], now: base)
            }
            live.presenceLeases.updateLeaseExpiryMicrosecondsForTesting(
                connectionID: active,
                expiresAtMicroseconds: try PersistenceTimestamp(date: base).microseconds
            )
            let offline = try await live.presenceBatch([good], now: base)
            #expect(offline[good] == .observed(.init(roomID: room.roomID, targetUserID: peer, isOnline: false, expiresAt: base)))
        }
    }
}
