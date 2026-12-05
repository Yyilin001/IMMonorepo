import Foundation
import Testing
@testable import IMCore

struct SnapshotProjectionV3Tests {
    @Test(arguments: [UInt64(0), 1, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64.max])
    func sequencePersistenceBounds(sequence: UInt64) throws {
        let key = try SnapshotProjectionKey(projectionKind: "message", entityKey: "m")
        let event = try EventID("00000000-0000-0000-0000-000000000001")
        let payload = Data("{}".utf8)
        let wire = Data("""
            {"schema_version":\(SnapshotProjectionV3Codec.schemaVersion),"items":[{"projection_kind":"message","entity_key":"m","source_event_id":"\(event.rawValue)","sequence":\(sequence),"payload":"e30="}]}
            """.utf8)
        if sequence == 0 || sequence > UInt64(Int64.max) {
            #expect(throws: SnapshotProjectionV3Error.invalidItem) {
                _ = try SnapshotProjectionItem(key: key, sourceEventID: event, sequence: sequence, payload: payload)
            }
            #expect(throws: SnapshotProjectionV3Error.invalidItem) {
                _ = try SnapshotProjectionV3Codec.decode(wire)
            }
        } else {
            let item = try SnapshotProjectionItem(key: key, sourceEventID: event, sequence: sequence, payload: payload)
            let page = try SnapshotProjectionV3Page(items: [item])
            #expect(try SnapshotProjectionV3Codec.decode(wire) == page)
            let encoded = try SnapshotProjectionV3Codec.encode(page)
            #expect(try SnapshotProjectionV3Codec.decode(encoded).items.first?.sequence == sequence)
        }
    }

    @Test(arguments: [Int64(-1), Int64.min])
    func negativeWireSequenceIsRejected(sequence: Int64) throws {
        let wire = Data("""
            {"schema_version":\(SnapshotProjectionV3Codec.schemaVersion),"items":[{"projection_kind":"message","entity_key":"m","source_event_id":"00000000-0000-0000-0000-000000000001","sequence":\(sequence),"payload":"e30="}]}
            """.utf8)
        #expect(throws: SnapshotProjectionV3Error.invalidPage) {
            _ = try SnapshotProjectionV3Codec.decode(wire)
        }
    }

    @Test func pageRoundTripsInStableKeyOrder() throws {
        let first = try item(kind: "message", key: "0001", sequence: 4)
        let second = try item(kind: "message", key: "0002", sequence: 8)
        let page = try SnapshotProjectionV3Page(items: [first, second])

        let encoded = try SnapshotProjectionV3Codec.encode(page)

        #expect(try SnapshotProjectionV3Codec.decode(encoded) == page)
        #expect(page.firstKey == first.key)
        #expect(page.lastKey == second.key)
    }

    @Test func pageRejectsDuplicateOrDescendingKeys() throws {
        let later = try item(kind: "room", key: "b", sequence: 1)
        let earlier = try item(kind: "room", key: "a", sequence: 2)

        #expect(throws: SnapshotProjectionV3Error.invalidPage) {
            _ = try SnapshotProjectionV3Page(items: [later, earlier])
        }
        #expect(throws: SnapshotProjectionV3Error.invalidPage) {
            _ = try SnapshotProjectionV3Page(items: [earlier, earlier])
        }
    }

    @Test func itemAndPageSizeLimitsAreEnforced() throws {
        let oversized = Data(repeating: 1, count: SnapshotProjectionV3Codec.maximumItemBytes + 1)
        #expect(throws: SnapshotProjectionV3Error.invalidItem) {
            _ = try SnapshotProjectionItem(
                key: .init(projectionKind: "message", entityKey: "m"),
                sourceEventID: .init("00000000-0000-0000-0000-000000000001"),
                sequence: 1,
                payload: oversized
            )
        }
    }

    @Test func maximumValidItemAlwaysFitsAProtocolPage() throws {
        let item = try SnapshotProjectionItem(
            key: .init(
                projectionKind: String(repeating: "k", count: 64),
                entityKey: String(repeating: "e", count: 512)
            ),
            sourceEventID: .init("ffffffff-ffff-ffff-ffff-ffffffffffff"),
            sequence: UInt64(Int64.max),
            payload: Data(repeating: 0xff, count: SnapshotProjectionV3Codec.maximumItemBytes)
        )

        let encoded = try SnapshotProjectionV3Codec.encode(.init(items: [item]))

        #expect(encoded.count <= SnapshotProjectionV3Codec.maximumPageBytes)
        #expect(try SnapshotProjectionV3Codec.decode(encoded).items == [item])
    }

    private func item(kind: String, key: String, sequence: UInt64) throws -> SnapshotProjectionItem {
        try .init(
            key: .init(projectionKind: kind, entityKey: key),
            sourceEventID: .init(String(format: "00000000-0000-0000-0000-%012llu", sequence)),
            sequence: sequence,
            payload: Data("{\"value\":\(sequence)}".utf8)
        )
    }
}
