import Foundation
import IMActorContracts

/// 由组合根提供的类型化引导派发。它选择固定分片，
/// 不查找未知房间，也不调用普通的 RoomRef。
public struct ActorCreationBootstrapPort: Sendable {
    public let execute: @Sendable (ActorRoomBootstrapCommand, ContinuousClock.Instant) async throws -> ActorRoomCreationResult
    public let stage: @Sendable (ActorGroupCreationIntentWire, ActorGroupCreationManifestPageWire,
                                 ContinuousClock.Instant) async throws -> Void

    public init(execute: @escaping @Sendable (ActorRoomBootstrapCommand, ContinuousClock.Instant) async throws -> ActorRoomCreationResult,
                stage: @escaping @Sendable (ActorGroupCreationIntentWire, ActorGroupCreationManifestPageWire,
                                            ContinuousClock.Instant) async throws -> Void) {
        self.execute = execute
        self.stage = stage
    }
}
