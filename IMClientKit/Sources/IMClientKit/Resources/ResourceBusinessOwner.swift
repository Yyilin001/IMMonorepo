import Foundation
import IMCore

public enum ResourceBusinessOwner: Hashable, Sendable {
    case profileIntent(UUID)
    case groupAvatar(RoomID, GroupAvatarOperationID)
    var kind: String { switch self { case .profileIntent: "profile"; case .groupAvatar: "group" } }
    var token: String { switch self { case .profileIntent(let id): id.uuidString; case .groupAvatar(_, let id): id.rawValue } }
}
public struct ResourceBusinessOwnerEntry: Equatable, Identifiable, Sendable {
    public var id: ResourceBusinessOwner { owner }
    public let owner: ResourceBusinessOwner
    public let createdAt: Date
}
public struct ResourceBusinessOwnerCursor: Equatable, Sendable {
    let transfer: ManagedResourceTransferID
    let createdAt: Date
    let kind: String
    let token: String
}
public struct ResourceBusinessOwnerQuery: Equatable, Sendable {
    public let transfer: ManagedResourceTransferID
    public let before: ResourceBusinessOwnerCursor?
    public let limit: Int
    public init(transfer: ManagedResourceTransferID, before: ResourceBusinessOwnerCursor? = nil, limit: Int = 25) throws {
        guard (1...100).contains(limit), before.map({ $0.transfer == transfer }) ?? true else { throw ResourceStorageError.invalidRecord }
        self.transfer = transfer; self.before = before; self.limit = limit
    }
}
public struct ResourceBusinessOwnerPage: Equatable, Sendable {
    public let entries: [ResourceBusinessOwnerEntry]
    public let nextCursor: ResourceBusinessOwnerCursor?
}
public enum ResourceBusinessOwnerSnapshot: Equatable, Sendable {
    case available(ResourceBusinessOwnerPage), unavailable
}
public struct ResourceProfileDispositionPlan: Equatable, Identifiable, Sendable {
    public enum Effect: Equatable, Sendable { case withdrawUnsubmittedChange, releaseFinishedSource }
    public let id: UUID
    public let transfer: ManagedResourceTransferID
    public var effect: Effect { intent.workID == nil ? .withdrawUnsubmittedChange : .releaseFinishedSource }
    let incarnation: UUID
    let owner: UUID
    let intent: ProfileIntent
}
