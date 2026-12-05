import Foundation
import GRDB
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("pending-intent lookup indexes")
struct PendingIntentIndexTests {
    @Test("the local-store migration creates every semantic pending-intent index")
    func createsSemanticIntentIndexes() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "im-pending-intent-indexes-\(UUID().uuidString).sqlite")
        _ = try GRDBLocalSyncStore(
            databaseURL: url,
            installationBinding: .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000990")!)
        )
        let database = try DatabasePool(path: url.path)
        let actual = try database.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND name IN ('operation_work_intent','operation_work_order')"
            )
        }
        #expect(Set(actual) == [
            "operation_work_intent",
            "operation_work_order"
        ])
    }

    @Test("the local-store migration indexes terminal command expiry")
    func createsTerminalRetentionIndexes() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "im-terminal-retention-indexes-\(UUID().uuidString).sqlite")
        _ = try GRDBLocalSyncStore(
            databaseURL: url,
            installationBinding: .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000996")!)
        )
        let database = try DatabasePool(path: url.path)
        let actual = try database.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'operation_work_retention'"
            )
        }
        #expect(Set(actual) == [
            "operation_work_retention",
        ])
    }
}
