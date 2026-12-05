import Foundation
import IMCore

extension IMAuthorPresentationStart {
    func domain() throws -> AuthorPresentationStart {
        guard let stream = UUID(uuidString: streamID), let view = UUID(uuidString: viewID),
              messageRoomIds.count <= AuthorPresentationStart.maximumMessageRooms else {
            throw GatewaySessionError.unsupportedCommand
        }
        return try .init(streamID: stream, viewID: view, messageRoomIDs: messageRoomIds.map { try RoomID($0) })
    }
}
