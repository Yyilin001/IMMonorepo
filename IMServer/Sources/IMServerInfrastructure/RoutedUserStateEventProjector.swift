import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// 解析用户当前归属并投递事件；持久化回执保证重试不重复分配序号。
public struct RoutedUserStateEventProjector: UserStateEventProjecting {
    private let routeFence: any UserShardRouteFencing
    private let registry: any UserShardStorageResolving
    private let controlSchema: String

    /// routeFence 必须使用独立于 registry 数据写入的连接池。
    public init(routeFence: any UserShardRouteFencing, registry: any UserShardStorageResolving,
                controlSchema: String = "im") throws {
        guard controlSchema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw UserStateEventError.invalidEvent
        }
        self.controlSchema = controlSchema
        self.routeFence = routeFence
        self.registry = registry
    }

    public func project(_ event: UserStateEvent) async throws -> UInt64 {
        try await routeFence.withCurrentRoute(for: event.userID) { route, control in
            guard let sql = control as? any SQLDatabase, event.userID.uuidValue != nil else {
                throw UserStateEventError.corruptPersistenceState
            }
            let owner = try registry.location(for: route.bucket)
            let resolvedPayload = event.kind == .directReadReceipt
                ? try await resolveDirectReadReceiptCandidate(event, sql: sql, schema: controlSchema)
                : nil
            let target = (owner.database as? EventLoopBalancedDatabase)?.usingObservationSource(.userStateProjection) ?? owner.database
            let projection = try await PostgresUserStateEventProjector(database: target, schema: owner.schema)
                .projectResolved(event, projectionPayload: resolvedPayload)

            return projection.sequence
        }
    }
}
