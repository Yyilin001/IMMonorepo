import IMServerContracts
import Foundation
import IMCore
import SwiftProtobuf

/// 限制序列化后信封的大小，包括显式的延后结果。
public struct RoomLatestVisibleCommandService: Sendable {
    private let reader: any RoomLatestVisibleReading
    private let maximumResponseBytes: Int

    public init(reader: any RoomLatestVisibleReading, maximumResponseBytes: Int = 48 * 1024) throws {
        guard (8192...(48 * 1024)).contains(maximumResponseBytes) else { throw RoomRecoveryReadError.invalidRequest }
        self.reader = reader; self.maximumResponseBytes = maximumResponseBytes
    }

    public func batch(_ request: IMRoomLatestVisibleBatch, actorUserID: UserID) async throws -> IMEnvelope {
        guard actorUserID.uuidValue != nil, !request.roomIds.isEmpty, request.roomIds.count <= 100 else {
            throw RoomRecoveryReadError.invalidRequest
        }
        let ids = try request.roomIds.map { raw -> RoomID in
            guard let uuid = try? UUID(wireBytes: raw) else { throw RoomRecoveryReadError.invalidRequest }
            return .init(uuid: uuid)
        }
        guard Set(ids).count == ids.count else { throw RoomRecoveryReadError.invalidRequest }
        let values = try await reader.latestVisible(roomIDs: ids, actorUserID: actorUserID)
        try Task.checkCancellation()
        guard Set(values.keys) == Set(ids) else { throw RoomRecoveryReadError.corruptPersistence }
        var response = IMEnvelope()
        response.roomLatestVisibleBatchResult.rooms = try ids.map { id in
            guard let roomBytes = id.wireBytes else { throw RoomRecoveryReadError.invalidRequest }
            var item = IMRoomLatestVisibleResult()
            item.roomID = roomBytes; item.retry.retryAfterSeconds = 1
            return item
        }
        guard try response.serializedData().count <= maximumResponseBytes else { throw RoomRecoveryReadError.invalidRequest }
        for (index, id) in ids.enumerated() {
            try Task.checkCancellation()
            var item = response.roomLatestVisibleBatchResult.rooms[index]
            switch values[id]! {
            case .retry: continue
            case .unavailable: item.unavailable = .init()
            case .snapshot(let snapshot):
                guard snapshot.roomID == id else { throw RoomRecoveryReadError.corruptPersistence }
                var wire = IMRoomLatestVisibleSnapshot()
                wire.ownerEpoch = snapshot.ownerEpoch; wire.viewerMembershipRevision = snapshot.membershipRevision
                wire.head = snapshot.head
                if let message = snapshot.latest {
                    let milliseconds = (message.createdAt.timeIntervalSince1970 * 1000).rounded(.down)
                    guard milliseconds.isFinite, milliseconds >= Double(Int64.min), milliseconds < Double(Int64.max),
                          message.mediaCount <= Int(UInt32.max),
                          let messageBytes = message.id.wireBytes,
                          let senderBytes = message.senderID.wireBytes else { throw RoomRecoveryReadError.corruptPersistence }
                    wire.latest.messageID = messageBytes; wire.latest.senderUserID = senderBytes
                    wire.latest.roomSequence = message.sequence; wire.latest.messageRevision = message.revision
                    wire.latest.preview = message.preview; wire.latest.mediaCount = UInt32(message.mediaCount)
                    wire.latest.createdAtMs = Int64(milliseconds)
                }
                item.snapshot = wire
            }
            let previous = response.roomLatestVisibleBatchResult.rooms[index]
            response.roomLatestVisibleBatchResult.rooms[index] = item
            if try response.serializedData().count > maximumResponseBytes {
                response.roomLatestVisibleBatchResult.rooms[index] = previous
            }
        }
        return response
    }
}
