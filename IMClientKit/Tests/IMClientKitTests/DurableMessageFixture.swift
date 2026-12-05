import Foundation
import GRDB
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

/// Lifecycle tests use the production freeze/handoff transaction rather than a
/// test-only legacy outbox. The returned snapshot includes the persisted stage.
@discardableResult
func persistDurableMessage(in store: GRDBLocalSyncStore, roomID: RoomID,
                           clientMessageID: ClientMessageID, text: String) async throws -> SendIntent {
    let intent = try SendIntent(id: UUID(), roomID: roomID, clientMessageID: clientMessageID,
                                  text: text, attachmentJobIDs: [])
    try await store.freezeMetadataSendIntent(intent)
    _ = try await store.handOffSendIntent(intent.id)
    return try await store.databasePool.read { db in
        guard let saved = try GRDBLocalSyncStore.readSendIntent(intent.id, db: db) else {
            throw ResourceJournalError.invalidRecord
        }
        return saved
    }
}

func savedDurableMessages(in store: GRDBLocalSyncStore) async throws -> [SendIntent] {
    try await store.databasePool.read { db in
        try String.fetchAll(db, sql: "SELECT intent_id FROM send_intents ORDER BY created_at,intent_id").map { value in
            guard let id = UUID(uuidString: value), let intent = try GRDBLocalSyncStore.readSendIntent(id, db: db) else {
                throw ResourceJournalError.invalidRecord
            }
            return intent
        }
    }
}
