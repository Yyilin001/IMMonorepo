import IMServerContracts
import IMCore

extension AuthorPresentationPageSample {
    init?(page: IMGroupEventPage) {
        guard let room = try? RoomID(page.roomID) else { return nil }
        self.init(roomID: room, events: page.events.prefix(Self.maximumEvents).lazy.compactMap { event in
            guard let source = try? EventID(event.sourceEventID) else { return nil }
            return try? GroupEventLogEntry(sourceEventID: source, roomSequence: event.roomSequence,
                projectionKind: event.projectionKind, payload: event.payload)
        })
    }
}
