import Foundation
import IMCore
import Testing
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

struct PersonalPreferenceReceiptCodecTests {
    private let actorUUID = "00000000-0000-4000-8000-000000000001"
    private let roomUUID = "00000000-0000-4000-8000-000000000002"
    private let operationUUID = "00000000-0000-4000-8000-000000000003"
    private let otherRoomUUID = "00000000-0000-4000-8000-000000000004"

    private func receipt() throws -> IMPersonalPreferenceReceipt {
        var value = IMPersonalPreferenceReceipt()
        value.actorUserID = testUUIDWireBytes(actorUUID)
        value.roomID = testUUIDWireBytes(roomUUID)
        value.operationID = testUUIDWireBytes(operationUUID)
        value.kind = .conversationState
        value.fingerprintVersion = 1; value.fingerprint = Data(repeating: 3, count: 32)
        value.resolvedAtMs = 1000
        var state = IMConversationStateSet()
        state.roomID = testUUIDWireBytes(roomUUID); state.isPinned = true; state.updatedAtMs = 1000; state.revision = 1
        value.conversationState = state
        return value
    }
    @Test func originalReceiptDecodesAndRejectsCrossScopeValue() throws {
        var wire = try receipt()
        let value = try PersonalPreferenceReceiptCodec.decode(wire)
        #expect(value.identity.accountID == (try UserID(actorUUID)))
        wire.conversationState.roomID = testUUIDWireBytes(otherRoomUUID)
        #expect(throws: (any Error).self) { try PersonalPreferenceReceiptCodec.decode(wire) }
    }
    @Test func invalidOutcomeAndRevisionAreNotProofs() throws {
        var wire = try receipt()
        wire.conversationState.revision = 0
        #expect(throws: (any Error).self) { try PersonalPreferenceReceiptCodec.decode(wire) }
        wire = try receipt(); wire.closed = false
        #expect(throws: (any Error).self) { try PersonalPreferenceReceiptCodec.decode(wire) }
        wire = try receipt(); wire.rejected = .init(); wire.rejected.reason = .revisionConflict
        #expect(throws: (any Error).self) { try PersonalPreferenceReceiptCodec.decode(wire) }
        wire.rejected.currentRevision = 0
        #expect(try PersonalPreferenceReceiptCodec.decode(wire).outcome == .rejected(.revisionConflict(current: .initial)))
        wire.rejected.reason = .permissionDenied
        #expect(throws: (any Error).self) { try PersonalPreferenceReceiptCodec.decode(wire) }
    }
}
