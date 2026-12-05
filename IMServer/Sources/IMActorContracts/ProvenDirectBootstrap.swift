import Foundation
import IMCore

/// Fixed owner placement is supplied only by the authenticated control owner.
public struct ProvenDirectBootstrap: Codable, Equatable, Sendable {
    public let command: DirectRoomOperationCommand
    public let roomID: RoomID
    public let roomShardID: String
    public init(command: DirectRoomOperationCommand, roomID: RoomID, roomShardID: String) {
        self.command = command; self.roomID = roomID; self.roomShardID = roomShardID
    }
}
public struct ProvenDirectRecovery: Codable, Equatable, Sendable {
    public let request: DirectRoomOperationRecoveryRequest
    public let roomID: RoomID
    public let roomShardID: String
    public init(request: DirectRoomOperationRecoveryRequest, roomID: RoomID, roomShardID: String) {
        self.request = request; self.roomID = roomID; self.roomShardID = roomShardID
    }
}
