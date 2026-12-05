import Foundation
import IMCore
import Testing
@testable import IMServerGateway

struct AuthorPresentationContextWireTests {
    @Test func allContextsRoundTripAndMalformedContextsFailClosed() throws {
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let pairs: [(IMProfilePresentationKey.OneOf_Context, ProfileViewContext)] = [
            (.relationship(true), .relationship), (.directConversation(true), .directConversation),
            (.roomID(room.rawValue), .room(room)), (.groupJoinReviewRoomID(room.rawValue), .groupJoinReview(room))]
        for (wire, context) in pairs {
            var key = IMProfilePresentationKey(); key.userID = user.rawValue; key.context = wire
            let decoded = try IMProfilePresentationKey(serializedBytes: key.serializedData())
            #expect(try decoded.domain() == .init(userID: user, context: context))
        }
        for context: IMProfilePresentationKey.OneOf_Context? in [nil, .relationship(false), .directConversation(false),
            .roomID("bad"), .groupJoinReviewRoomID("bad")] {
            var key = IMProfilePresentationKey(); key.userID = user.rawValue; key.context = context
            #expect(throws: (any Error).self) { try key.domain() }
        }
    }

    @Test func startBoundsAndReceiptsValidateFullKeys() throws {
        var start = IMAuthorPresentationStart(); start.streamID = UUID().uuidString; start.viewID = UUID().uuidString
        #expect(try start.domain().messageRoomIDs.isEmpty)
        start.messageRoomIds = (0..<9).map { _ in UUID().uuidString }
        #expect(throws: (any Error).self) { try start.domain() }
        let user = UUID().uuidString
        var relationship = IMProfilePresentationKey(); relationship.userID = user; relationship.relationship = true
        var direct = IMProfilePresentationKey(); direct.userID = user; direct.directConversation = true
        var receipt = IMAuthorPresentationReceipt(); receipt.streamID = start.streamID; receipt.viewID = start.viewID
        receipt.sequence = 1; receipt.keys = [relationship, direct]; receipt.minimumRemainingMilliseconds = 0
        #expect(try receipt.domain().keys.count == 2)
        receipt.keys = [relationship, relationship]
        #expect(throws: (any Error).self) { try receipt.domain() }
    }
}
