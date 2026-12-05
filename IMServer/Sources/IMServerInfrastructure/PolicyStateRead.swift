import Foundation
import IMActorContracts
import IMServerApplication

/// Cache hits and cold loads share the caller deadline, without a second logical queue.
/// The policy Owner coalesces first loads; SQL uses its control connection budget.
package func readPolicyState<Value: Sendable>(
    callerDeadline: ContinuousClock.Instant,
    cachedOperation: (@Sendable () async throws -> Value?)? = nil,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    do {
        try Task.checkCancellation()
        guard callerDeadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        if let cached = try await cachedOperation?() {
            try Task.checkCancellation()
            guard callerDeadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            return cached
        }
        return try await operation()
    } catch PolicyAuthorizationLifecycleError.busy {
        throw RoomCallFailure.notAccepted(.overloaded)
    }
}
