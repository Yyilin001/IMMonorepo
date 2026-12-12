import Foundation
import IMCore
import IMRealtimeProtocol

/// 支持按房间尾部倒序拉取事件页的传输协议（用于 1 RTT 首屏直达与按需补洞）。
public protocol ClientGroupEventTailTransport: Sendable {
    func pullGroupEventTail(
        roomID: RoomID,
        beforeRoomSequence: UInt64,
        pageSize: Int
    ) async throws -> ClientGroupEventTailPage
}

/// 支持原子应用倒序尾部事件页并维护本地空洞区间的存储协议。
public protocol LocalGroupEventTailStore: Sendable {
    func applyGroupEventTailPage(_ page: ClientGroupEventTailPage) async throws -> GroupEventTailApplyResult
    func roomEventGaps(roomID: RoomID) async throws -> [RoomEventGap]
}

extension GRDBLocalSyncStore: LocalGroupEventTailStore {}

extension ProtobufSyncTransport: ClientGroupEventTailTransport {
    public func pullGroupEventTail(
        roomID: RoomID,
        beforeRoomSequence: UInt64,
        pageSize: Int
    ) async throws -> ClientGroupEventTailPage {
        guard pageSize > 0, pageSize <= GroupEventLogLimits.maximumPageSize,
              let roomBytes = roomID.wireBytes else {
            throw RealtimeTransportError.unexpectedResponse
        }
        var request = IMEnvelope()
        request.groupEventTailPull = .init()
        request.groupEventTailPull.roomID = roomBytes
        request.groupEventTailPull.beforeRoomSequence = beforeRoomSequence
        request.groupEventTailPull.pageSize = UInt32(pageSize)
        let response = try await requestEnvelope(request)
        guard case .groupEventTailPage(let page)? = response.body else {
            try throwServerErrorIfPresent(response)
            throw RealtimeTransportError.unexpectedResponse
        }
        return try decodeGroupEventTailPage(page, roomID: roomID, beforeRoomSequence: beforeRoomSequence, pageSize: pageSize)
    }

    func decodeGroupEventTailPage(
        _ page: IMGroupEventTailPage,
        roomID: RoomID,
        beforeRoomSequence: UInt64,
        pageSize: Int
    ) throws -> ClientGroupEventTailPage {
        guard let pageRoomID = try? RoomID(wireBytes: page.roomID),
              pageRoomID == roomID,
              page.events.count <= pageSize,
              page.headRoomSequence <= UInt64(Int64.max),
              page.oldestReturnedSequence <= UInt64(Int64.max),
              page.newestReturnedSequence <= UInt64(Int64.max),
              beforeRoomSequence == 0 || page.newestReturnedSequence < beforeRoomSequence,
              page.logTrimmedThroughRoomSequence <= UInt64(Int64.max)
        else {
            throw RealtimeTransportError.unexpectedResponse
        }
        let events: [ClientGroupEvent] = try page.events.map { wire in
            if beforeRoomSequence > 0, wire.roomSequence >= beforeRoomSequence {
                throw RealtimeTransportError.unexpectedResponse
            }
            guard wire.roomSequence > 0,
                  wire.roomSequence <= UInt64(Int64.max),
                  wire.hasPayload,
                  let sourceEventID = try? EventID(wireBytes: wire.sourceEventID),
                  let projectionKind = wire.payload.projectionKind,
                  let payloadBytes = try? wire.payload.serializedDeterministicData(),
                  !payloadBytes.isEmpty
            else {
                throw RealtimeTransportError.unexpectedResponse
            }
            return try ClientGroupEvent(
                sourceEventID: sourceEventID,
                roomSequence: wire.roomSequence,
                projectionKind: projectionKind,
                payload: payloadBytes
            )
        }
        return try ClientGroupEventTailPage(
            roomID: pageRoomID,
            events: events,
            oldestReturnedSequence: page.oldestReturnedSequence,
            newestReturnedSequence: page.newestReturnedSequence,
            headRoomSequence: page.headRoomSequence,
            hasOlder: page.hasOlder_p,
            logTrimmedThroughRoomSequence: page.logTrimmedThroughRoomSequence
        )
    }
}
