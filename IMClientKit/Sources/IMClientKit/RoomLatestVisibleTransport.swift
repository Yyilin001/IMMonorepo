import Foundation
import IMCore

public enum ClientRoomLatestVisibleResult: Equatable, Sendable {
    case snapshot(RoomLatestVisible)
    case unavailable
    case retry(afterSeconds: UInt32)
}

public protocol ClientRoomLatestVisibleTransport: Sendable {
    func latestVisible(roomIDs: [RoomID]) async throws -> [RoomID: ClientRoomLatestVisibleResult]
}

extension ProtobufSyncTransport: ClientRoomLatestVisibleTransport {
    public func latestVisible(roomIDs: [RoomID]) async throws -> [RoomID: ClientRoomLatestVisibleResult] {
        guard !roomIDs.isEmpty, roomIDs.count <= 100, roomIDs.allSatisfy({ $0.uuidValue != nil }) else {
            throw RealtimeTransportError.unexpectedResponse
        }
        let ids = Set(roomIDs)
        var request = IMEnvelope()
        request.roomLatestVisibleBatch.roomIds = ids.map(\.rawValue).sorted()
        let response = try await requestEnvelope(request)
        guard case .roomLatestVisibleBatchResult(let batch)? = response.body else {
            try throwServerErrorIfPresent(response)
            throw RealtimeTransportError.unexpectedResponse
        }
        guard batch.rooms.count == ids.count else { throw RealtimeTransportError.unexpectedResponse }
        var result: [RoomID: ClientRoomLatestVisibleResult] = [:]
        for item in batch.rooms {
            let id = try RoomID(item.roomID)
            guard ids.contains(id), result[id] == nil else { throw RealtimeTransportError.unexpectedResponse }
            switch item.result {
            case .unavailable: result[id] = .unavailable
            case .retry(let retry): result[id] = .retry(afterSeconds: retry.retryAfterSeconds)
            case .snapshot(let wire):
                let latest: RoomLatestVisible.Message?
                if wire.hasLatest {
                    guard let messageID = UUID(uuidString: wire.latest.messageID),
                          let senderID = UUID(uuidString: wire.latest.senderUserID) else {
                        throw RealtimeTransportError.unexpectedResponse
                    }
                    latest = try .init(id: .init(uuid: messageID), senderID: .init(uuid: senderID),
                        sequence: wire.latest.roomSequence, revision: wire.latest.messageRevision,
                        preview: wire.latest.preview, mediaCount: Int(wire.latest.mediaCount),
                        createdAt: Date(timeIntervalSince1970: Double(wire.latest.createdAtMs) / 1000))
                } else { latest = nil }
                result[id] = .snapshot(try .init(roomID: id, ownerEpoch: wire.ownerEpoch,
                    membershipRevision: wire.viewerMembershipRevision, head: wire.head, latest: latest))
            case nil: throw RealtimeTransportError.unexpectedResponse
            }
        }
        return result
    }
}
