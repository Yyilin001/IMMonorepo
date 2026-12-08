import Foundation
import IMCore

package protocol GatewayReadReceiptHandling: Sendable {
    var managesForegroundWriteAdmission: Bool { get }
    func record(_ request: AuthenticatedReadReceipt) async throws -> ReadReceiptOutcome
    func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID, cursor: String?, pageSize: Int) async throws -> ReadReceiptReadersPage
}

package protocol GatewayMessageSendOperationHandling: MessageSendOperationHandling {
    var managesForegroundWriteAdmission: Bool { get }
}

extension GatewayReadReceiptHandling {
    package var managesForegroundWriteAdmission: Bool { false }
}

package protocol GatewayLiveActivityHandling: Sendable {
    func preferences(userID: UserID, now: Date) async throws -> LiveActivityPreferences
    func presence(roomID: RoomID, viewerUserID: UserID, now: Date) async throws -> PresenceState
    func authorizeTyping(roomID: RoomID, actorUserID: UserID, now: Date) async throws
}

package protocol GatewayRoomMembershipDirectoryHandling: Sendable {
    func list(_ request: RoomMembershipDirectoryRequest) async throws -> RoomMembershipDirectoryPage
}



public protocol GatewayConversationCapabilitiesHandling: Sendable {
    func setConversationState(actorUserID: UserID, command: ConversationStateCommand) async throws -> PersonalPreferenceReceipt
}

package protocol GatewayGroupEventLogHandling: Sendable {
    func pull(roomID: RoomID, actorUserID: UserID, afterRoomSequence: UInt64, pageSize: Int) async throws -> GroupEventLogPage
    func pullTail(roomID: RoomID, actorUserID: UserID, beforeRoomSequence: UInt64, pageSize: Int) async throws -> GroupEventTailLogPage
    func subscribe(roomID: RoomID, actorUserID: UserID) async throws -> GroupEventSubscription
}

package extension GatewayGroupEventLogHandling {
    func pullTail(
        roomID _: RoomID,
        actorUserID _: UserID,
        beforeRoomSequence _: UInt64,
        pageSize _: Int
    ) async throws -> GroupEventTailLogPage {
        throw GroupEventLogError.invalidRequest
    }
}
