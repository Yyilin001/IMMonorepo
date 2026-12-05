@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("Room receipt domain mapping")
struct ActorRoomReceiptMapperTests {
    @Test("record, replay, readers and batch outcomes preserve every field")
    func fullFields() throws {
        let room = try RoomID("room-1")
        let user = try UserID("user-1")
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let receipt = try ReadReceipt(roomID: room, userID: user,
            readThroughRoomSequence: 42, recordedAt: time)
        for outcome in [ReadReceiptOutcome.recorded(receipt), .idempotent(receipt),
                        .idempotencyConflict] {
            let wire = ActorRecordReadReceiptResultWire(outcome)
            let decoded = try JSONDecoder().decode(ActorRecordReadReceiptResultWire.self,
                from: JSONEncoder().encode(wire))
            #expect(try decoded.domainValue() == outcome)
        }
        let reader = ReadReceiptReader(userID: user)
        let page = try ReadReceiptReadersPage(roomID: room,
            messageID: MessageID("message-1"), readers: [reader], nextCursor: "next")
        let pageWire = ActorReadReceiptReadersPageWire(page)
        let encodedReader = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(pageWire.readers[0])) as? [String: Any])
        #expect(Set(encodedReader.keys) == ["userID"])
        #expect(try pageWire.domainValue() == page)
        #expect(try JSONDecoder().decode(ActorReadReceiptReadersPageWire.self,
            from: JSONEncoder().encode(pageWire)) == pageWire)
        let results: [ReadReceiptRecordResult] = [
            .success(.recorded(receipt)), .failure(.ownerChanged),
            .success(.idempotent(receipt)), .failure(.roomSequenceNotFound),
        ]
        let batch = try ActorReadReceiptRecordBatchResultWire(results, expectedCount: 4)
        #expect(try batch.domainValue(expectedCount: 4) == results)
        let request = try ActorRecordReadReceiptWire(roomID: room, actorUserID: user,
            operationID: ReadReceiptOperationID("receipt-1"), readThroughRoomSequence: 42)
        let stamped = try ActorReadReceiptRecordBatchWire(requests: [request]).recordRequests(now: time)
        #expect(stamped.count == 1)
        #expect(stamped[0].command.readThroughRoomSequence == 42)
        #expect(stamped[0].now == time)
    }

    @Test("duplicate reader and invalid sequence throw; profile content is a separate contract")
    func invalid() throws {
        let room = try RoomID("room-1")
        let user = try UserID("user-1")
        let valid = ActorReadReceiptReaderWire(userID: user)
        let duplicate = ActorReadReceiptReadersPageWire(roomID: room,
            messageID: try MessageID("message-1"), readers: [valid, valid], nextCursor: nil)
        #expect(throws: ReadReceiptValidationError.invalidReaderPage) {
            try duplicate.domainValue()
        }
        #expect(throws: (any Error).self) {
            try ActorReadReceiptWire(roomID: room, userID: user,
                readThroughRoomSequence: 0,
                recordedAt: Date(timeIntervalSince1970: 1_700_000_000)).domainValue()
        }
        let noncanonical = ActorPublicIdentityWire(userID: user, handle: "Reader_1",
            displayName: "Reader", accountKind: .regular)
        #expect(throws: ActorRoomDirectoryWireError.invalidIdentity) {
            try noncanonical.domainValue()
        }
    }
}

@Suite("Room receipt error mapping")
struct ActorRoomReceiptErrorMapperTests {
    @Test("store rejection and admission busy have different wire cases")
    func failures() throws {
        let store = ActorRoomReceiptFailureWire(ReadReceiptStoreError.ownerChanged)
        let busy = ActorRoomReceiptFailureWire(RoomReceiptAdmissionError.serverBusy)
        #expect(store == .store(.ownerChanged))
        #expect(busy == .serverBusy)
        #expect(store.domainValue() == .store(.ownerChanged))
        #expect(busy.domainValue() == .serverBusy)
        for value in [RoomReceiptResult.recordFailure(store),
                      .recordFailure(busy), .readersFailure(.invalidRequest)] {
            #expect(try JSONDecoder().decode(RoomReceiptResult.self,
                from: JSONEncoder().encode(value)) == value)
        }
    }
}
