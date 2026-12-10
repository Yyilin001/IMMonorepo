import Foundation
import Testing
@testable import IMCore

struct SnapshotProjectionV3Tests {
    @Test(arguments: [UInt64(0), 1, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64.max])
    func sequencePersistenceBounds(sequence: UInt64) throws {
        let key = try SnapshotProjectionKey(projectionKind: "room", entityKey: "m")
        let event = try EventID("00000000-0000-0000-0000-000000000001")
        let payload = Data([0x0A, 0x02, 0x08, 0x01])
        let wire = try rawBinaryPage(kind: "room", entityKey: "m", event: event, sequence: sequence, payload: payload)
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
            #expect(encoded == wire)
            #expect(try SnapshotProjectionV3Codec.decode(encoded).items.first?.sequence == sequence)
        }
    }

    @Test(arguments: [Int64(-1), Int64.min])
    func negativeWireSequenceIsRejected(sequence: Int64) throws {
        let event = try EventID("00000000-0000-0000-0000-000000000001")
        let wire = try rawBinaryPage(
            kind: "room",
            entityKey: "m",
            event: event,
            sequence: UInt64(bitPattern: sequence),
            payload: Data([0x01])
        )
        #expect(throws: SnapshotProjectionV3Error.invalidItem) {
            _ = try SnapshotProjectionV3Codec.decode(wire)
        }
    }

    @Test func unsupportedVersionAndTrailingBytesAreRejected() throws {
        let first = try item(kind: "room", key: "0001", sequence: 4)
        let page = try SnapshotProjectionV3Page(items: [first])
        var wrongVersion = try SnapshotProjectionV3Codec.encode(page)
        wrongVersion[7] ^= 0x01
        #expect(throws: SnapshotProjectionV3Error.unsupportedSchemaVersion) {
            _ = try SnapshotProjectionV3Codec.decode(wrongVersion)
        }

        var trailing = try SnapshotProjectionV3Codec.encode(page)
        trailing.append(0x00)
        #expect(throws: SnapshotProjectionV3Error.invalidPage) {
            _ = try SnapshotProjectionV3Codec.decode(trailing)
        }
    }

    @Test func pageRoundTripsInStableKeyOrder() throws {
        let first = try item(kind: "room", key: "0001", sequence: 4)
        let second = try item(kind: "room", key: "0002", sequence: 8)
        let page = try SnapshotProjectionV3Page(items: [first, second])

        let encoded = try SnapshotProjectionV3Codec.encode(page)

        #expect(try SnapshotProjectionV3Codec.decode(encoded) == page)
        #expect(page.firstKey == first.key)
        #expect(page.lastKey == second.key)

        let digestHex = SnapshotV3Digest.page(encoded)
        let digestBytes = try SnapshotV3Digest.hexToWireBytes(digestHex)
        #expect(digestBytes.count == 32)
        #expect(try SnapshotV3Digest.wireBytesToHex(digestBytes) == digestHex)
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
                key: .init(projectionKind: "room", entityKey: "m"),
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
            payload: Data([UInt8(sequence & 0xFF)])
        )
    }

    private func rawBinaryPage(kind: String, entityKey: String, event: EventID, sequence: UInt64, payload: Data) throws -> Data {
        var out = Data([0x49, 0x4D, 0x53, 0x33])
        var v = SnapshotProjectionV3Codec.schemaVersion.bigEndian
        withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        var count = UInt16(1).bigEndian
        withUnsafeBytes(of: &count) { out.append(contentsOf: $0) }
        let kindUTF8 = Data(kind.utf8)
        out.append(UInt8(kindUTF8.count))
        out.append(kindUTF8)
        let keyUTF8 = Data(entityKey.utf8)
        var keyLen = UInt16(keyUTF8.count).bigEndian
        withUnsafeBytes(of: &keyLen) { out.append(contentsOf: $0) }
        out.append(keyUTF8)
        out.append(try event.requireWireBytes())
        var seq = sequence.bigEndian
        withUnsafeBytes(of: &seq) { out.append(contentsOf: $0) }
        var pLen = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &pLen) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}
