import IMServerContracts
import IMActorContracts
import IMActorRuntime

/// 工作器扫描只提供提示；每次修改都凭服务明确配置的维护权限
/// 获取新的逻辑房间轮次。
public struct RoomRefMaintenanceInvoker: RoomMaintenanceInvoking {
    private let directory: RoomCoreCommands

    public init(directory: RoomCoreCommands) { self.directory = directory }

    public func invoke(_ command: RoomMaintenanceCommand,
                       deadline: ContinuousClock.Instant) async throws -> RoomMaintenanceResult {
        let response = try await directory.call(.maintenance(command),
            principal: .service, deadline: deadline)
        guard case .maintenance(let result) = response else { throw RoomCallFailure.outcomeUnknown }
        return result
    }
}
