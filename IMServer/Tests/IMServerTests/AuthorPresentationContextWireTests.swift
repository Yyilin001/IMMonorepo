import Foundation
import IMCore
import Testing
@testable import IMServerGateway

struct AuthorPresentationContextWireTests {
    @Test func allContextsRoundTripAndMalformedContextsFailClosed() throws {
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let userBytes = try user.requireWireBytes(), roomBytes = try room.requireWireBytes()
        let pairs: [(IMProfilePresentationKey.OneOf_Context, ProfileViewContext)] = [
            (.relationship(true), .relationship), (.directConversation(true), .directConversation),
            (.roomID(roomBytes), .room(room)), (.groupJoinReviewRoomID(roomBytes), .groupJoinReview(room))]
        for (wire, context) in pairs {
            var key = IMProfilePresentationKey(); key.userID = userBytes; key.context = wire
            let decoded = try IMProfilePresentationKey(serializedBytes: key.serializedData())
            #expect(try decoded.domain() == .init(userID: user, context: context))
        }
        for context: IMProfilePresentationKey.OneOf_Context? in [nil, .relationship(false), .directConversation(false),
            .roomID(Data("bad".utf8)), .groupJoinReviewRoomID(Data("bad".utf8))] {
            var key = IMProfilePresentationKey(); key.userID = userBytes; key.context = context
            #expect(throws: (any Error).self) { try key.domain() }
        }
    }

    @Test func startBoundsAndReceiptsValidateFullKeys() throws {
        var start = IMAuthorPresentationStart(); start.streamID = UUID().wireBytes; start.viewID = UUID().wireBytes
        #expect(try start.domain().messageRoomIDs.isEmpty)
        start.messageRoomIds = (0..<9).map { _ in UUID().wireBytes }
        #expect(throws: (any Error).self) { try start.domain() }
        let user = UUID().wireBytes
        var relationship = IMProfilePresentationKey(); relationship.userID = user; relationship.relationship = true
        var direct = IMProfilePresentationKey(); direct.userID = user; direct.directConversation = true
        var receipt = IMAuthorPresentationReceipt(); receipt.streamID = start.streamID; receipt.viewID = start.viewID
        receipt.sequence = 1; receipt.keys = [relationship, direct]; receipt.minimumRemainingMilliseconds = 0
        #expect(try receipt.domain().keys.count == 2)
        receipt.keys = [relationship, relationship]
        #expect(throws: (any Error).self) { try receipt.domain() }
    }
}
