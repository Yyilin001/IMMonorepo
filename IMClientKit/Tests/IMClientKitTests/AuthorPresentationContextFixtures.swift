import Foundation
import IMCore

// Single-room construction shorthand for existing fixtures. The current wire
// always carries complete keys and has no legacy room/user-ID decoder.
extension AuthorPresentationInterests {
    init(streamID: UUID, viewID: UUID, roomID: RoomID, sequence: UInt64, userIDs: [UserID]) throws {
        try self.init(streamID: streamID, viewID: viewID, sequence: sequence,
            keys: userIDs.map { .init(userID: $0, context: .room(roomID)) })
    }
    var userIDs: [UserID] { keys.map(\.userID) }
}
extension AuthorPresentationReceipt {
    init(streamID: UUID, viewID: UUID, roomID: RoomID, sequence: UInt64, userIDs: [UserID], minimumRemainingMilliseconds: Int64) throws {
        try self.init(streamID: streamID, viewID: viewID, sequence: sequence,
            keys: userIDs.map { .init(userID: $0, context: .room(roomID)) }, minimumRemainingMilliseconds: minimumRemainingMilliseconds)
    }
    var userIDs: [UserID] { keys.map(\.userID) }
}
extension AuthorPresentationDelta {
    init(streamID: UUID, viewID: UUID, sequence: UInt64, actorUserID: UserID, deviceID: DeviceID,
         roomID: RoomID, serverViewAgeMilliseconds: Int64, batch: ProfilePresentationBatchResponse,
         retryAfterMilliseconds: Int64? = nil) throws {
        try self.init(streamID: streamID, viewID: viewID, sequence: sequence, actorUserID: actorUserID,
            deviceID: deviceID, serverViewAgeMilliseconds: serverViewAgeMilliseconds,
            batch: batch, retryAfterMilliseconds: retryAfterMilliseconds)
    }
}

@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
extension AuthorPresentationView {
    var roomID: RoomID { messageRoomIDs[0] }
}
extension AuthorPresentationReceiver {
    func beginView(streamID: UUID, roomID: RoomID) throws -> AuthorPresentationView {
        try beginView(streamID: streamID, messageRoomIDs: [roomID])
    }
    func beginView(streamID: UUID, roomID: RoomID, at instant: ContinuousClock.Instant) throws -> AuthorPresentationView {
        try beginView(streamID: streamID, messageRoomIDs: [roomID], at: instant)
    }
}
extension AuthorPresentationReceivingState {
    mutating func beginView(streamID: UUID, roomID: RoomID, at instant: ContinuousClock.Instant) throws -> AuthorPresentationView {
        try beginView(streamID: streamID, messageRoomIDs: [roomID], at: instant)
    }
}
extension TLSFrameConnection {
    func beginAuthorPresentationView(roomID: RoomID) throws -> AuthorPresentationView {
        try beginAuthorPresentationView(messageRoomIDs: [roomID])
    }
}

// Only the single-room fixtures use this projection; no wire field exists.
extension AuthorPresentationDelta {
    var roomID: RoomID { batch.results[0].key.context.authorizationRoomID! }
}
