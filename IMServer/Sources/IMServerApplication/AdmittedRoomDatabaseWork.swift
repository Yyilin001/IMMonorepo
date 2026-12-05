import IMServerContracts
import Foundation
import IMActorContracts

/// 仅在物理 SQL 边界获取许可。Gateway 或 Account 调用方等待 RoomRef
/// 或房间预留时，绝不持有该许可。
package func withAdmittedRoomDatabaseWork<Value: Sendable>(
    _ admission: DatabaseWorkAdmissionController?,
    workClass: DatabaseWorkClass,
    callerDeadline: ContinuousClock.Instant,
    interactiveReadPurpose: InteractiveReadAdmissionPurpose = .ordinary,
    operation: @Sendable () async throws -> Value
) async throws -> Value {
    try Task.checkCancellation()
    guard callerDeadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
    guard let admission else { return try await operation() }
    switch await admission.acquire(workClass, callerDeadline: callerDeadline, interactiveReadPurpose: interactiveReadPurpose) {
    case .rejected(.queueFull): throw RoomCallFailure.notAccepted(.overloaded)
    case .rejected(.timeout):
        throw RoomCallFailure.notAccepted(callerDeadline <= .now ? .deadlineExceeded : .overloaded)
    case .cancelled: throw RoomCallFailure.notAccepted(.cancelled)
    case .admitted: break
    }
    do {
        try Task.checkCancellation()
        guard callerDeadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        let value = try await operation()
        await admission.release(workClass, interactiveReadPurpose: interactiveReadPurpose)
        return value
    } catch {
        await admission.release(workClass, interactiveReadPurpose: interactiveReadPurpose)
        throw error
    }
}
