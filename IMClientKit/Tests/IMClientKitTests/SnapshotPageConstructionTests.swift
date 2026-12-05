import Foundation
import IMCore
import IMClientKit
import Testing

struct SnapshotPageConstructionTests {
    @Test(arguments: ["index", "count"], [Int.min, -1, 0, 1, 499, 500, 501, 4095, 4096, Int.max])
    func bounds(field: String, value: Int) throws {
        let key = try SnapshotProjectionKey(projectionKind: "message", entityKey: "message")
        func construct() throws -> Int {
            let page = try ClientSnapshotPage(index: field == "index" ? value : 0, digest: "digest", firstKey: key, lastKey: key, itemCount: field == "count" ? value : 1, payload: Data())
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
