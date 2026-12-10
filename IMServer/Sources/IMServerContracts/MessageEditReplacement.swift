import Foundation
import IMCore
import IMRealtimeProtocol

/// 已获授权的完整编辑结果值。
///
/// 变更顺序仍由所属房间事件决定；本值只保留不可变的接受身份，
/// 以便重放和投影校验能追溯到原始接受事件。
package struct MessageEditReplacement: Equatable, Sendable {
    package let schemaVersion: Int
    package let acceptedEventID: UUID
    package let acceptedMembershipRevision: Int64
    package let state: MessageProjectionState

    package init(state: MessageProjectionState, acceptance: MessageAcceptanceFact) throws {
        guard state.messageRevision > 1, !state.isWithdrawn,
              acceptance.roomSequence > 0,
              state.acceptedRoomSequence == UInt64(acceptance.roomSequence),
              acceptance.membershipRevision >= 0
        else { throw MessageProjectionStateError.invalidPayload }
        schemaVersion = 1
        acceptedEventID = acceptance.eventID
        acceptedMembershipRevision = acceptance.membershipRevision
        self.state = state
    }

    package func toWirePayload() throws -> IMRoomMessageEditReplacement {
        var wire = IMRoomMessageEditReplacement()
        wire.schemaVersion = UInt32(schemaVersion)
        wire.acceptedEventID = acceptedEventID.wireBytes
        wire.acceptedMembershipRevision = UInt64(acceptedMembershipRevision)
        wire.state = try state.toAcceptedWirePayload()
        return wire
    }

    package static func decode(from edited: IMRoomMessageEditedPayload) throws -> Self {
        guard edited.hasReplacement else {
            throw MessageProjectionStateError.invalidPayload
        }
        let replacement = edited.replacement
        guard replacement.schemaVersion == 1,
              replacement.hasState,
              replacement.acceptedMembershipRevision <= UInt64(Int64.max),
              let acceptedEventID = try? UUID(wireBytes: replacement.acceptedEventID),
              let headerRoomID = try? RoomID(wireBytes: edited.roomID),
              let headerMessageID = try? MessageID(wireBytes: edited.messageID)
        else {
            throw MessageProjectionStateError.invalidPayload
        }
        let entities: [MessageEntity]
        do {
            entities = try edited.entities.map(RealtimeWirePrimitivesCodec.decode(entity:))
        } catch {
            throw MessageProjectionStateError.invalidPayload
        }
        let state = try MessageProjectionState(wire: replacement.state)
        guard !state.isWithdrawn,
              state.messageRevision > 1,
              state.messageID == headerMessageID,
              state.roomID == headerRoomID,
              edited.messageRevision == state.messageRevision,
              edited.roomSequence > state.acceptedRoomSequence,
              edited.text == state.text,
              entities == state.entities
        else {
            throw MessageProjectionStateError.invalidPayload
        }
        return try Self(
            state: state,
            acceptance: MessageAcceptanceFact(
                eventID: acceptedEventID,
                membershipRevision: Int64(replacement.acceptedMembershipRevision),
                roomSequence: Int64(state.acceptedRoomSequence)
            )
        )
    }
}
