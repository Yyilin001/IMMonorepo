import IMV2ServerApplication
import IMV2ServerContracts
import Foundation
import IMV2Core

/// 网关通过 RoomRef 读取房间事件，成员权限由房间查询路径校验。
public struct V2RoomRefGroupEventLogClient: Sendable, V2GatewayGroupEventLogHandling {
    private let service: V2GroupEventLogService

    public init(rooms: V2RoomRefQueryClient) {
        service = .init(store: RoomRefEventLogStore(rooms: rooms))
    }

    public func pull(roomID: RoomID, actorUserID: UserID,
                     afterRoomSequence: UInt64, pageSize: Int) async throws -> V2GroupEventLogPage {
        try await service.pull(roomID: roomID, actorUserID: actorUserID,
                               afterRoomSequence: afterRoomSequence, pageSize: pageSize)
    }

    public func subscribe(roomID: RoomID, actorUserID: UserID) async throws -> V2GroupEventSubscription {
        try await service.subscribe(roomID: roomID, actorUserID: actorUserID)
    }

}

private struct RoomRefEventLogStore: V2GroupEventLogStore {
    let rooms: V2RoomRefQueryClient

    func pull(roomID: RoomID, actorUserID: UserID,
              afterRoomSequence: UInt64, pageSize: Int) async throws -> V2GroupEventLogPage {
        try await rooms.pull(roomID: roomID, actorUserID: actorUserID,
                             afterRoomSequence: afterRoomSequence, pageSize: pageSize)
    }

    func subscribe(roomID: RoomID, actorUserID: UserID) async throws -> V2GroupEventSubscription {
        try await rooms.subscribeEligibility(roomID: roomID, actorUserID: actorUserID)
    }
}
