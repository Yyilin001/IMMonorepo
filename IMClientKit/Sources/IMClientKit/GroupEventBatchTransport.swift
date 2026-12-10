import Foundation
import IMCore

extension ProtobufSyncTransport {
    public func pullGroupEventPages(_ requests: [ClientGroupEventPull]) async throws -> [RoomID: ClientGroupEventPageResult] {
        guard (1...16).contains(requests.count), Set(requests.map(\.roomID)).count == requests.count,
              requests.allSatisfy({ $0.roomID.uuidValue != nil && (1...32).contains($0.pageSize)
                  && $0.afterRoomSequence <= UInt64(Int64.max) })
        else { throw RealtimeTransportError.unexpectedResponse }
        var envelope = IMEnvelope()
        envelope.groupEventPullBatch.rooms = requests.map { request in
            var wire = IMGroupEventPull(); wire.roomID = request.roomID.wireBytes ?? Data()
            wire.afterRoomSequence = request.afterRoomSequence; wire.pageSize = UInt32(request.pageSize)
            return wire
        }
        let response = try await requestEnvelope(envelope)
        guard case .groupEventPageBatch(let batch)? = response.body else {
            try throwServerErrorIfPresent(response); throw RealtimeTransportError.unexpectedResponse
        }
        guard batch.rooms.count == requests.count else { throw RealtimeTransportError.unexpectedResponse }
        let byRoom = Dictionary(uniqueKeysWithValues: requests.map { ($0.roomID, $0) })
        var result: [RoomID: ClientGroupEventPageResult] = [:]
        for item in batch.rooms {
            guard let room = try? RoomID(wireBytes: item.roomID) else { throw RealtimeTransportError.unexpectedResponse }
            guard let request = byRoom[room], result[room] == nil else { throw RealtimeTransportError.unexpectedResponse }
            switch item.result {
            case .page(let page):
                result[room] = .page(try decodeGroupEventPage(page, roomID: room,
                    afterRoomSequence: request.afterRoomSequence, pageSize: request.pageSize))
            case .error(let error):
                if error.code == "BATCH_PAGE_REQUIRES_SINGLE_PULL" {
                    // A large individual event uses the original frame budget.
                    // This is a size fallback, never an authorization fallback.
                    do { result[room] = .page(try await pullGroupEvents(roomID: room,
                        afterRoomSequence: request.afterRoomSequence, pageSize: request.pageSize)) }
                    catch let failure as RealtimeTransportError { result[room] = .failure(failure) }
                } else {
                    var failure = IMEnvelope(); failure.error = error
                    do { try throwServerErrorIfPresent(failure); throw RealtimeTransportError.unexpectedResponse }
                    catch let failure as RealtimeTransportError { result[room] = .failure(failure) }
                }
            case nil: throw RealtimeTransportError.unexpectedResponse
            }
        }
        return result
    }
}
