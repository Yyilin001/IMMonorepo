import IMServerContracts
import IMCore

extension AuthorPresentationPageSample {
    init?(page: IMGroupEventPage) {
        guard let room = try? RoomID(wireBytes: page.roomID) else { return nil }
        self.init(roomID: room, events: page.events.prefix(Self.maximumEvents).lazy.compactMap { event in
            guard event.hasPayload,
                  let projectionKind = event.payload.projectionKind,
                  let source = try? EventID(wireBytes: event.sourceEventID),
                  let payloadBytes = try? event.payload.serializedData() else { return nil }
            return try? GroupEventLogEntry(sourceEventID: source, roomSequence: event.roomSequence,
                projectionKind: projectionKind, payload: payloadBytes)
        })
    }
}
