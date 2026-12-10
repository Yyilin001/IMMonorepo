import Foundation
import IMCore

/// Wire receipts are immutable proofs; projections alone cannot settle a command.
enum PersonalPreferenceReceiptCodec {
    static func decode(_ wire: IMPersonalPreferenceReceipt) throws -> PersonalPreferenceReceipt {
        guard let version = UInt16(exactly: wire.fingerprintVersion), wire.resolvedAtMs <= UInt64(Int64.max) else {
            throw RealtimeTransportError.unexpectedResponse
        }
        guard let account = try? UserID(wireBytes: wire.actorUserID),
              let room = try? RoomID(wireBytes: wire.roomID),
              let operationID = try? ConversationPreferenceOperationID(wireBytes: wire.operationID)
        else {
            throw RealtimeTransportError.unexpectedResponse
        }
        let identity: OperationIdentity
        switch wire.kind {
        case .conversationState:
            identity = try .init(accountID: account, scope: .room(room), operation: .conversationPreference(operationID))
        default: throw RealtimeTransportError.unexpectedResponse
        }
        let outcome: PersonalPreferenceTerminalOutcome
        switch wire.outcome {
        case .conversationState(let value):
            guard value.updatedAtMs >= 0, value.muteUntilMs >= 0,
                  let valueRoomID = try? RoomID(wireBytes: value.roomID),
                  let revision = PersonalPreferenceRevision(rawValue: value.revision) else { throw RealtimeTransportError.unexpectedResponse }
            outcome = .committed(.conversationState(try .init(roomID: valueRoomID, isPinned: value.isPinned,
                isArchived: value.isArchived, muteUntil: value.muteUntilMs == 0 ? nil : Date(timeIntervalSince1970: Double(value.muteUntilMs) / 1000),
                updatedAt: Date(timeIntervalSince1970: Double(value.updatedAtMs) / 1000), revision: revision)))
        case .rejected(let rejection):
            switch rejection.reason {
            case .revisionConflict:
                guard rejection.hasCurrentRevision, let revision = PersonalPreferenceRevision(rawValue: rejection.currentRevision) else { throw RealtimeTransportError.unexpectedResponse }
                outcome = .rejected(.revisionConflict(current: revision))
            case .permissionDenied, .notFound, .expiredUnsubmitted:
                guard !rejection.hasCurrentRevision else { throw RealtimeTransportError.unexpectedResponse }
                switch rejection.reason {
                case .permissionDenied: outcome = .rejected(.permissionDenied)
                case .notFound: outcome = .rejected(.notFound)
                default: outcome = .rejected(.expiredUnsubmitted)
                }
            default: throw RealtimeTransportError.unexpectedResponse
            }
        case .closed(true): outcome = .closed
        default: throw RealtimeTransportError.unexpectedResponse
        }
        return try .init(identity: identity, fingerprint: .init(version: version, digest: wire.fingerprint),
                         outcome: outcome, resolvedAtMilliseconds: wire.resolvedAtMs)
    }
}
