import Foundation
import IMCore
@testable import IMServerContracts

/// Gateway unit fixtures construct domain commands without a live Actor Host.
/// Production receipts use RoomRefReadReceiptClient and its activation executor.
struct ReadReceiptTestService: GatewayReadReceiptHandling {
    let store: any ReadReceiptStore
    let now: @Sendable () -> Date

    init(store: any ReadReceiptStore, now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.now = now
    }

    func record(_ request: AuthenticatedReadReceipt) async throws -> ReadReceiptOutcome {
        let command = try RecordReadReceiptCommand(roomID: request.roomID,
            actorUserID: request.actorUserID, operationID: request.operationID,
            readThroughRoomSequence: request.readThroughRoomSequence)
        return try await store.record(command: command, now: now())
    }

    func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID,
                 cursor: String?, pageSize: Int) async throws -> ReadReceiptReadersPage {
        try await store.readers(roomID: roomID, messageID: messageID,
            actorUserID: actorUserID, cursor: cursor, pageSize: pageSize)
    }
}
