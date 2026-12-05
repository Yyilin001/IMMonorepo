import FluentKit

/// A borrowed operation transaction has not committed when its write body returns.
/// Only its outer receipt owner may publish a durable completion.
enum RoomWriteTransactionOwnership: Sendable {
    case store
    case operationReceipt

    var borrowsTransaction: Bool { self == .operationReceipt }
}

/// Owns transaction entry and completion. Path components only
/// receive the borrowed connection and cannot choose a different commit boundary.
struct RoomWriteTransactionCoordinator: Sendable {
    let database: any Database
    let ownership: RoomWriteTransactionOwnership
    let hasActivationScope: Bool

    func run<Value: Sendable>(
        _ operation: @escaping @Sendable (any Database) async throws -> Value
    ) async throws -> Value {
        try await withPostgresTransactionRetry(database: database,
            classifyCommitFailure: hasActivationScope, useRoomDeadline: hasActivationScope,
            existingTransaction: ownership.borrowsTransaction) { transaction in
            let result = try await operation(transaction)
            return result
        }
    }

    func runWithFenceContext<Value: Sendable>(
        _ operation: @escaping @Sendable (any Database, ConfiguredRoomFenceContext?) async throws -> Value
    ) async throws -> Value {
        try await withPostgresTransactionRetryWithRoomContext(database: database,
            classifyCommitFailure: hasActivationScope, useRoomDeadline: hasActivationScope,
            existingTransaction: ownership.borrowsTransaction) { transaction, context in
            let result = try await operation(transaction, context)
            return result
        }
    }
}
