import IMServerContracts
import IMActorContracts

/// 只有明确证明没有业务写入被接受，才可判定为回滚。
/// 驱动、取消和 COMMIT 后的故障都会保守地退役整个轮次。
package func roomDomainCompletion<Value: Sendable>(_ error: any Error) -> RoomTransactionCompletion<Value> {
    if let failure = error as? RoomCallFailure {
        switch failure {
        case .notAccepted(let reason), .rolledBack(let reason): return .rolledBack(reason)
        case .outcomeUnknown: return .outcomeUnknown
        }
    }
    if let failure = error as? RoomActorStateError {
        switch failure {
        case .roomNotFound: return .rolledBack(.notFound)
        case .ownerChanged, .activationChanged: return .rolledBack(.staleActivation)
        // Epoch exhaustion proves nothing about a business transaction.
        case .epochExhausted, .outcomeUnknown: return .outcomeUnknown
        }
    }
    if error is RoomOwnerFenceError { return .rolledBack(.staleActivation) }
    if let failure = error as? HostRoomRecoveryBatchError {
        switch failure {
        case .busy: return .rolledBack(.overloaded)
        case .deadlineExceeded: return .rolledBack(.deadlineExceeded)
        case .oversized, .corruptResult: return .outcomeUnknown
        }
    }
    return .outcomeUnknown
}
