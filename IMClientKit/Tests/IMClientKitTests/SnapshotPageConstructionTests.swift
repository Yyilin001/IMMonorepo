import Foundation
import IMCore
import IMClientKit
import IMRealtimeProtocol
import Testing

struct SnapshotPageConstructionTests {
    @Test(arguments: ["index", "count"], [Int.min, -1, 0, 1, 499, 500, 501, 4095, 4096, Int.max])
    func bounds(field: String, value: Int) throws {
        let targetUserID = "00000000-0000-4000-8000-000000000001"
        let key = try SnapshotProjectionKey(projectionKind: "contact_alias", entityKey: targetUserID)
        var wirePayload = IMPersonalSyncPayload()
        wirePayload.contactAlias.targetUserID = try UserID(targetUserID).requireWireBytes()
        wirePayload.contactAlias.revision = 1
        let item = try SnapshotProjectionItem(key: key, sourceEventID: .init(uuid: UUID()), sequence: 1, payload: wirePayload.serializedDeterministicData())
        let pageBytes = try SnapshotProjectionV3Codec.encode(.init(items: [item]))
        let digest = SnapshotV3Digest.page(pageBytes)
        func construct() throws -> Int {
            let page = try ClientSnapshotPage(index: field == "index" ? value : 0, digest: digest, firstKey: key, lastKey: key, itemCount: field == "count" ? value : 1, payload: pageBytes)
            return field == "index" ? page.index : page.itemCount
        }
        let valid = field == "index" ? (0..<SnapshotProjectionV3Codec.maximumPageCount).contains(value) : (1...SnapshotProjectionV3Codec.maximumPageItems).contains(value)
        if valid { #expect(try construct() == value) }
        else {
            let error: ClientSyncError = field == "index" ? .snapshotMismatch : .snapshotProjectionConflict
            #expect(throws: error) { try construct() }
        }
    }
}
