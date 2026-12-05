import Foundation
import IMCore

/// A queued intent has no expected revision until it reaches the head of its key.
public enum PersonalPreferenceTarget: Equatable, Codable, Sendable {
    case conversation(roomID: RoomID, isPinned: Bool, isArchived: Bool, muteUntil: Date?)
    var kind: OperationKind {
        switch self { case .conversation: .conversationPreference }
    }
    var orderingKey: String {
        switch self {
        case .conversation(let room, _, _, _): "conversationPreference/\(room.rawValue)"
        }
    }
    func freeze(id: UUID, revision: PersonalPreferenceRevision, deadline: Date) throws -> FrozenPersonalPreference {
        guard let milliseconds = UInt64(exactly: (deadline.timeIntervalSince1970 * 1000).rounded(.towardZero)) else { throw OperationWorkError.invalidRecord }
        switch self {
        case .conversation(let room, let pinned, let archived, let mute):
            return .conversation(try .init(operationID: .init(id.uuidString), roomID: room, isPinned: pinned, isArchived: archived,
                muteUntil: mute, expectedRevision: revision, firstSubmissionDeadlineMilliseconds: milliseconds))
        }
    }
}

enum FrozenPersonalPreference: Equatable, Codable, Sendable {
    case conversation(ConversationStateCommand)
    func identity(accountID: UserID) throws -> OperationIdentity {
        switch self { case .conversation(let command): try command.identity(actorUserID: accountID)
        }
    }
    func fingerprint(accountID: UserID) throws -> OperationFingerprint {
        switch self { case .conversation(let command): try command.fingerprint(actorUserID: accountID)
        }
    }
    var expectedRevision: PersonalPreferenceRevision {
        switch self { case .conversation(let command): command.expectedRevision }
    }
    func validate(_ receipt: PersonalPreferenceReceipt, accountID: UserID) throws {
        guard receipt.identity == (try identity(accountID: accountID)), receipt.fingerprint == (try fingerprint(accountID: accountID)) else { throw OperationWorkError.identityConflict }
        switch (self, receipt.outcome) {
        case (.conversation(let command), .committed(.conversationState(let state))):
            guard state.isPinned == command.isPinned, state.isArchived == command.isArchived, state.muteUntil == command.muteUntil,
                  state.revision.rawValue > 0, state.revision.rawValue - 1 == command.expectedRevision.rawValue else { throw OperationWorkError.identityConflict }
        default: break
        }
    }
}
