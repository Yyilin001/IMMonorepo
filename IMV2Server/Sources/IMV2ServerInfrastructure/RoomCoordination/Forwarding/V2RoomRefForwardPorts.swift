import IMV2ServerApplication
import IMV2ServerContracts
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2Core

/// 供来源准备、回执工作器和目标导入投递共用。
/// 调用方无需处理 ActorID、所有者地址或激活纪元。
public struct V2RoomRefForwardPort: Sendable {
    private let directory: V2RoomCoreCommands
    public init(directory: V2RoomCoreCommands) { self.directory = directory }

    public func execute(_ command: V2RoomForwardCommand,
                        deadline: ContinuousClock.Instant) async throws -> V2RoomForwardResult {
        guard !command.requiresReservation else { throw V2RoomCallFailure.notAccepted(.invalidRequest) }
        let response = try await directory.call(.forward(command),
            principal: .service, deadline: deadline)
        guard case .forward(let value) = response else { throw V2RoomCallFailure.outcomeUnknown }
        if case .failure(let failure) = value { throw failure.domainError() }
        return value
    }
}
