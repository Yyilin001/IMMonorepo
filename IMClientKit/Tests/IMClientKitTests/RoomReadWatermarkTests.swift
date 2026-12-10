import Foundation
import GRDB
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

private let watermarkTestInstallationBinding = LocalInstallationBinding(
    value: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
)

struct RoomReadWatermarkTests {
    @Test("personal snapshots retain own read state without carrying room content", arguments: [false, true])
    func snapshotOwnReadWatermark(lowercasePayload: Bool) async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let room = RoomID(uuid: UUID())
        do {
            let reset = try ClientResetRequired(snapshotID: .init(uuid: UUID()), generation: 2,
                baseSequence: 10, expiresAt: .distantFuture)
            let item = try SnapshotProjectionItem(
                key: .init(projectionKind: "own_read_watermark", entityKey: room.rawValue.lowercased()),
                sourceEventID: .init(uuid: UUID()), sequence: 3,
                payload: testPersonalSyncPayloadData(projectionKind: "own_read_watermark", [
                    "room_id": lowercasePayload ? room.rawValue.lowercased() : room.rawValue.uppercased(),
                    "read_through_room_sequence": 42, "recorded_at_ms": 1_750_000_000_000]))
            let fixture = try makeSnapshotFixture(reset: reset, pages: [.init(items: [item])])
            try await store.beginReset(reset)
            try await store.beginSnapshotImport(fixture.manifest,
                initialDigest: SnapshotV3Digest.initial(baseSequence: 10, capabilityProfile: "base"))
            try await store.applySnapshotPage(fixture.pages[0], for: fixture.manifest)
            #expect(try await store.roomReadWatermark(roomID: room) == nil)
            try await store.prepareSnapshotActivation(fixture.manifest)
            try await store.activateAcknowledgedSnapshot(fixture.manifest)
            #expect(try await store.roomReadWatermark(roomID: room) == 42)
            #expect(try await store.messages(in: room).isEmpty)
            #expect(try await store.groupEventCursor(roomID: room) == 0)
            #expect(try await store.cursor()?.appliedSequence == 10)
            try await store.close()
            let reopened = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "state.sqlite"),
                installationBinding: watermarkTestInstallationBinding)
            #expect(try await reopened.roomReadWatermark(roomID: room) == 42)
            try await reopened.close()
        } catch { try? await store.close(); throw error }
    }

    @Test("an own-read-watermark projection advances the local read line", arguments: [Int64(-1), Int64(1750000000000)])
    func ownReadWatermarkAdvancesLocalState(milliseconds: Int64) async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let room = RoomID(uuid: UUID())

        _ = try await store.apply(batch([
            try watermarkRecord(sequence: 1, room: room, watermark: 42, recordedAtMilliseconds: milliseconds)
        ]))

        #expect(try await store.roomReadWatermark(roomID: room) == 42)
    }

    @Test("a stale or out-of-order watermark never moves the local read line backwards")
    func staleWatermarkIsIgnored() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let room = RoomID(uuid: UUID())

        // The second record is an older reading that arrives later. The local
        // line must keep the highest value because unread counts are derived
        // from it and a regression would resurrect already-read messages.
        _ = try await store.apply(batch([
            try watermarkRecord(sequence: 1, room: room, watermark: 42, recordedAtMilliseconds: 1_750_000_000_000),
            try watermarkRecord(sequence: 2, room: room, watermark: 7, recordedAtMilliseconds: 1_750_000_000_500)
        ]))
        #expect(try await store.roomReadWatermark(roomID: room) == 42)

        _ = try await store.apply(batch([
            try watermarkRecord(sequence: 3, room: room, watermark: 100, recordedAtMilliseconds: 1_750_000_001_000)
        ]))
        #expect(try await store.roomReadWatermark(roomID: room) == 100)
    }

    @Test("a malformed watermark payload is rejected instead of being applied")
    func malformedWatermarkIsRejected() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let room = RoomID(uuid: UUID())

        await #expect(throws: ClientSocialProjectionError.self) {
            _ = try await store.apply(batch([
                try ClientSyncRecord(
                    sequence: 1,
                    sourceEventID: .init(uuid: UUID()),
                    projectionKind: "own_read_watermark",
                    payload: try testPersonalSyncPayloadData(projectionKind: "own_read_watermark", [
                        "room_id": room.rawValue,
                        "read_through_room_sequence": 0,
                        "recorded_at_ms": 1_750_000_000_000
                    ])
                )
            ]))
        }
        #expect(try await store.roomReadWatermark(roomID: room) == nil)
    }

    @Test("a locally queued receipt advances the read line without a round trip")
    func queuedReceiptAdvancesLocalState() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let room = RoomID(uuid: UUID())
        // 传输永远失败：回执留在待发送状态，但进入房间的本地效果必须立刻生效，
        // 否则离线打开房间后未读会一直挂着，直到下次联网才归零。
        let user = UserID(uuid: UUID())
        try await store.databasePool.write { try $0.execute(sql:"UPDATE local_installation SET user_id=?",arguments:[user.rawValue]) }
        _ = try await store.enqueueReadReceiptIntent(accountID:user,roomID:room,readThrough:9)
        #expect(try await store.roomReadWatermark(roomID: room) == 9)
        #expect(try await store.roomReadWatermarks(roomIDs: [room]) == [room: 9])
        _ = try await store.prepareNextReadReceiptIntent(accountID:user)
        let pending = try #require(try await store.dueOperationWork(now:.now,kinds:[.readReceipt]).first)
        try await store.cancelUnsubmittedOperation(id:pending.id,now:.now)
        #expect(try await store.roomReadWatermark(roomID: room) == nil)

    }
}

private struct WatermarkFailingReceiptTransport: ClientReadReceiptTransport {
    func recordReadReceipt(roomID _: RoomID, operationID _: ReadReceiptOperationID, readThroughRoomSequence _: UInt64) async throws -> ClientReadReceipt {
        throw RealtimeTransportError.unexpectedResponse
    }



    func listReadReceiptReaders(roomID _: RoomID, messageID _: MessageID, cursor _: String?, pageSize _: Int) async throws -> ReadReceiptReadersPage {
        throw RealtimeTransportError.unexpectedResponse
    }
}

private func makeStore() throws -> (GRDBLocalSyncStore, URL) {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "im-watermark-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let store = try GRDBLocalSyncStore(
        databaseURL: directory.appending(path: "state.sqlite"),
        installationBinding: watermarkTestInstallationBinding
    )
    return (store, directory)
}

private func batch(_ records: [ClientSyncRecord]) throws -> ClientSyncBatch {
    try .init(
        generation: 1,
        records: records,
        nextSyncToken: .init("watermark-token"),
        receipt: .init("watermark-receipt"),
        hasMore: false,
        capabilityProfile: "base"
    )
}

private func watermarkRecord(
    sequence: UInt64,
    room: RoomID,
    watermark: UInt64,
    recordedAtMilliseconds: Int64
) throws -> ClientSyncRecord {
    try .init(
        sequence: sequence,
        sourceEventID: .init(uuid: UUID()),
        projectionKind: "own_read_watermark",
        payload: try testPersonalSyncPayloadData(projectionKind: "own_read_watermark", [
            "room_id": room.rawValue,
            "read_through_room_sequence": watermark,
            "recorded_at_ms": recordedAtMilliseconds
        ])
    )
}
