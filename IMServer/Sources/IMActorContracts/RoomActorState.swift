import IMCore

public enum RoomActorStateError: Error, Equatable, Sendable {
    case roomNotFound
    case ownerChanged
    case activationChanged
    case epochExhausted
    /// Persistence outcome could not be confirmed.
    case outcomeUnknown
}

/// 数据所有者查询封装在运行时内部；调用方只提供 RoomID。
public protocol RoomDataOwnerResolving: Sendable {
    func owner(for roomID: RoomID) async throws -> RoomDataOwner
}

public enum RoomActivationPhase: String, Codable, Sendable {
    case acquiring
    case restoring
    case ready
    case draining
    case uncertain
    case stopped
}
