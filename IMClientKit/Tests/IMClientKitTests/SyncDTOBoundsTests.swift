import Foundation
import IMCore
import IMClientKit
import IMRealtimeProtocol
import Testing

struct SyncDTOBoundsTests {
    @Test(arguments: [Double.nan, .infinity, -.infinity, -1, 0, 2_000, Double.greatestFiniteMagnitude])
    func resetExpiryDateBounds(seconds: Double) throws {
        func makeReset() throws -> ClientResetRequired {
            try .init(snapshotID: .init(uuid: UUID()), generation: 1, baseSequence: 0, expiresAt: Date(timeIntervalSince1970: seconds))
        }
        if seconds.isFinite {
            #expect(try makeReset().expiresAt == Date(timeIntervalSince1970: seconds))
        } else {
            #expect(throws: ClientSyncError.snapshotMismatch) { try makeReset() }
        }
    }

    @Test(arguments: ["record", "batch", "resetGeneration", "resetBase"], [UInt64(0), 1, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64.max])
    func construction(field: String, value: UInt64) throws {
        func construct() throws -> UInt64 {
            switch field {
            case "record":
                var payload = IMPersonalSyncPayload()
                payload.contactAlias.targetUserID = UUID().wireBytes
                payload.contactAlias.revision = 1
                return try ClientSyncRecord(sequence: value, sourceEventID: .init(uuid: UUID()), projectionKind: "contact_alias", payload: payload.serializedDeterministicData()).sequence
            case "batch": return try ClientSyncBatch(generation: value, records: [], nextSyncToken: .init("token"), receipt: .init("receipt"), hasMore: false, capabilityProfile: "base").generation
            default:
                let reset = try ClientResetRequired(snapshotID: .init(uuid: UUID()), generation: field == "resetGeneration" ? value : 1, baseSequence: field == "resetBase" ? value : 0, expiresAt: .distantFuture)
                return field == "resetGeneration" ? reset.generation : reset.baseSequence
            }
        }
        if value > UInt64(Int64.max) {
            #expect(throws: ClientSyncError.storageRangeExceeded) { try construct() }
        } else if value == 0 && field != "resetBase" {
            #expect(throws: field == "record" ? ClientSyncError.invalidRecordOrdering : .generationMismatch) { try construct() }
        } else { #expect(try construct() == value) }
    }
}
