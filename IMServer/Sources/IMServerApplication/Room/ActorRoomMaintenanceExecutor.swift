import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

/// 仅在宿主批准维护房间轮次后运行。
/// 扫描器的观测不能作为写入物理所有者数据库的权限依据。
public struct ActorRoomMaintenanceExecutor: Sendable {
    private let persistence: any RoomMaintenancePersisting
    private let now: @Sendable () -> Date

    package init(persistence: any RoomMaintenancePersisting,
                 now: @escaping @Sendable () -> Date = Date.init) {
        self.persistence = persistence
        self.now = now
    }

    public func execute(_ command: RoomMaintenanceCommand,
                        token: RoomActivationToken) async throws -> RoomMaintenanceResult {
        guard command.roomID == token.roomID else { throw RoomActorStateError.activationChanged }
        return try await persistence.execute(command, token: token, now: now())
    }
}
