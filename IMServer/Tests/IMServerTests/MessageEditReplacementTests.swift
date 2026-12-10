@testable import IMServerContracts
import Foundation
import IMCore
import IMRealtimeProtocol
import Testing

@Suite("Complete edit replacement contract")
struct MessageEditReplacementTests {
    @Test("complete state and acceptance identity round trip while malformed envelopes fail", arguments: ["valid", "missing", "schema", "origin", "membership", "revision_mismatch", "sequence", "text", "media", "entity", "withdrawn", "null", "room"])
    func validatesReplacement(_ defect: String) throws {
        let message = UUID().wireBytes, room = UUID().wireBytes
        var state = IMRoomMessageAcceptedPayload()
        state.messageID = message
        state.roomID = room
        state.roomSequence = 1
        state.timelineSequence = 1
        state.senderUserID = UUID().wireBytes
        state.serverCreatedAtMs = 1_750_000_000_000
        state.messageRevision = 3
        state.text = "current"

        var replacement = IMRoomMessageEditReplacement()
        replacement.schemaVersion = 1
        replacement.acceptedEventID = UUID().wireBytes
        replacement.acceptedMembershipRevision = 0

        var edited = IMRoomMessageEditedPayload()
        edited.messageID = message
        edited.roomID = room
        edited.roomSequence = 3
        edited.messageRevision = 3
        edited.text = "current"

        switch defect {
        case "schema": replacement.schemaVersion = 2
        case "origin": replacement.acceptedEventID = Data()
        case "membership": replacement.acceptedMembershipRevision = UInt64(Int64.max) + 1
        case "revision_mismatch": edited.messageRevision = 4
        case "sequence": edited.roomSequence = 1
        case "text": state.text = "other"
        case "media": state.mediaIds = [UUID().wireBytes]
        case "entity":
            var invalidEntity = IMMessageEntity()
            invalidEntity.offsetUtf16 = 0
            invalidEntity.lengthUtf16 = 3
            invalidEntity.kind = .unspecified
            edited.entities = [invalidEntity]
        case "withdrawn": state.isWithdrawn = true
        case "room": state.roomID = UUID().wireBytes
        default: break
        }
        if defect != "null" {
            replacement.state = state
        }
        if defect != "missing" {
            edited.replacement = replacement
        }
        if defect == "valid" {
            let parsed = try MessageEditReplacement.decode(from: edited)
            #expect(parsed.state.messageRevision == 3 && parsed.state.acceptedRoomSequence == 1)
            var reencoded = edited
            reencoded.replacement = try parsed.toWirePayload()
            #expect(try MessageEditReplacement.decode(from: reencoded) == parsed)
        } else {
            #expect(throws: MessageProjectionStateError.invalidPayload) { _ = try MessageEditReplacement.decode(from: edited) }
        }
    }
}
