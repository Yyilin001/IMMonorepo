import IMServerApplication
import IMServerContracts
import IMActorContracts
import IMActorRuntime
import IMCore

/// 供来源准备、回执工作器和目标导入投递共用。
/// 调用方无需处理 ActorID、所有者地址或激活纪元。
public struct RoomRefForwardPort: Sendable {
    private let directory: RoomCoreCommands
    public init(directory: RoomCoreCommands) { self.directory = directory }

    public func execute(_ command: RoomForwardCommand,
                        deadline: ContinuousClock.Instant) async throws -> RoomForwardResult {
        guard !command.requiresReservation else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        let response = try await directory.call(.forward(command),
            principal: .service, deadline: deadline)
        guard case .forward(let value) = response else { throw RoomCallFailure.outcomeUnknown }
        if case .failure(let failure) = value { throw failure.domainError() }
        return value
    }
}
