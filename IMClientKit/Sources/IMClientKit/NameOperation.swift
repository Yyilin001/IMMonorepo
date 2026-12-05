import Foundation
import IMCore

/// Only fields authored by this account. This value never grants a display lease for another user's profile.
public enum NameTarget: Equatable, Codable, Sendable {
    case contact(UserID)
    case group(RoomID)
    var orderingKey: String {
        switch self { case .contact(let id): "contactAlias/\(id.rawValue)"; case .group(let id): "groupNickname/\(id.rawValue)" }
    }
    var kind: OperationKind { switch self { case .contact: .contactAlias; case .group: .groupNickname } }
}
public struct NameSnapshot: Equatable, Codable, Sendable {
    public let target: NameTarget
    public let name: String?
    public let revision: ProfileRevision?
    public init(target: NameTarget, name: String?, revision: ProfileRevision?) {
        self.target = target; self.name = name; self.revision = revision
    }
}

enum FrozenNameOperation: Equatable, Codable, Sendable {
    case contact(ContactAliasUpdateCommand)
    case group(GroupNicknameUpdateCommand)
    init(accountID: UserID, target: NameTarget, name: String?, revision: ProfileRevision?, id: UUID, deadline: Date) throws {
        guard let milliseconds = UInt64(exactly: (deadline.timeIntervalSince1970 * 1000).rounded(.towardZero)) else { throw OperationWorkError.invalidRecord }
        switch target {
        case .contact(let target): self = .contact(try .init(ownerUserID: accountID, targetUserID: target,
            operationID: .init(id.uuidString), expectedRevision: revision, remarkName: name, firstSubmissionDeadlineMilliseconds: milliseconds))
        case .group(let room): self = .group(try .init(actorUserID: accountID, roomID: room,
            operationID: .init(id.uuidString), expectedRevision: revision, nickname: name, firstSubmissionDeadlineMilliseconds: milliseconds))
        }
    }
    var identity: OperationIdentity { switch self { case .contact(let c): c.identity; case .group(let c): c.identity } }
    var fingerprint: OperationFingerprint { switch self { case .contact(let c): c.fingerprint; case .group(let c): c.fingerprint } }
    var target: NameTarget { switch self { case .contact(let c): .contact(c.targetUserID); case .group(let c): .group(c.roomID) } }
    var name: String? { switch self { case .contact(let c): c.remarkName; case .group(let c): c.nickname } }
    var revision: ProfileRevision? { switch self { case .contact(let c): c.expectedRevision; case .group(let c): c.expectedRevision } }
    func validate(_ receipt: NameReceipt) throws {
        guard receipt.identity == identity, receipt.fingerprint == fingerprint else { throw OperationWorkError.identityConflict }
        switch (self, receipt) {
        case (.contact(let c), .contact(let r)):
            if case .committed(let value) = r.outcome {
                guard value.remarkName == c.remarkName, value.revision.rawValue > 0,
                      value.revision.rawValue - 1 == (c.expectedRevision?.rawValue ?? 0) else { throw OperationWorkError.identityConflict }
            }
        case (.group(let c), .group(let r)):
            if case .committed(let value) = r.outcome {
                guard value.groupNickname == c.nickname, value.revision.rawValue > 0,
                      value.revision.rawValue - 1 == (c.expectedRevision?.rawValue ?? 0) else { throw OperationWorkError.identityConflict }
            }
        default: throw OperationWorkError.identityConflict
        }
    }
}
enum NameReceipt: Codable, Sendable {
    case contact(ContactAliasUpdateReceipt)
    case group(GroupNicknameUpdateReceipt)
    var identity: OperationIdentity { switch self { case .contact(let r): r.identity; case .group(let r): r.identity } }
    var fingerprint: OperationFingerprint { switch self { case .contact(let r): r.fingerprint; case .group(let r): r.fingerprint } }
    var state: OperationExecutionState {
        switch self {
        case .contact(let r): switch r.outcome { case .committed: .committed; case .closed: .closed; case .rejected(.revisionConflict): .conflicted; case .rejected: .rejected }
        case .group(let r): switch r.outcome { case .committed: .committed; case .closed: .closed; case .rejected(.revisionConflict): .conflicted; case .rejected: .rejected }
        }
    }
    var snapshot: NameSnapshot? {
        switch self {
        case .contact(let r): if case .committed(let v) = r.outcome { return .init(target: .contact(v.targetUserID), name: v.remarkName, revision: v.revision) }
        case .group(let r): if case .committed(let v) = r.outcome { return .init(target: .group(v.roomID), name: v.groupNickname, revision: v.revision) }
        }
        return nil
    }
}
public struct NameIntentSnapshot: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let target: NameTarget
    public let name: String?
    public let work: OperationWork
}
