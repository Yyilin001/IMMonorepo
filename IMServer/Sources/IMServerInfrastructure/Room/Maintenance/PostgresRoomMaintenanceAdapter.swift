import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts

struct PostgresRoomMaintenanceAdapter: RoomMaintenancePersisting {
    private let retention: PostgresRoomLogRetentionStore
    private let bookkeeping: PostgresRoomBookkeepingStore
    private let timeouts: RoomActivationSQLTimeouts

    init(database: any Database, timeouts: RoomActivationSQLTimeouts) {
        self.retention = .init(database: database)
        self.bookkeeping = .init(database: database, timeouts: timeouts)
        self.timeouts = timeouts
    }

    func execute(_ command: RoomMaintenanceCommand, token: RoomActivationToken,
                 now: Date) async throws -> RoomMaintenanceResult {
        switch command {
        case .trimLog(let request):
            let mode: RoomLogRetentionMode = request.mode == .window ? .window : .permanent
            let report = try await retention.trimRoomLog(token: token, mode: mode,
                window: request.windowSeconds, now: now, timeouts: timeouts)
            return .logTrimmed(.init(advancedFloor: report.trimmedRooms == 1,
                deletedEvents: report.deletedEvents))
        case .purgeBookkeeping(let request):
            let report = try await bookkeeping.purge(token: token, now: now,
                retention: request.retentionSeconds,
                idempotencyRetention: request.idempotencyRetentionSeconds,
                rowLimit: request.rowLimit)
            return .bookkeepingPurged(report)
        }
    }
}

public extension ActorRoomMaintenanceExecutor {
    init(database: any Database, timeouts: RoomActivationSQLTimeouts = .default,
         now: @escaping @Sendable () -> Date = Date.init) {
        self.init(persistence: PostgresRoomMaintenanceAdapter(database: database,
            timeouts: timeouts), now: now)
    }
}
