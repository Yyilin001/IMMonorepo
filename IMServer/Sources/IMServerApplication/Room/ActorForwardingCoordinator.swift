import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

/// 组合入口使用 R2 的规范预留协调器实现此端口，
/// 然后以两个精确令牌调用双房间领域执行器。
public struct ActorForwardPairPort: Sendable {
    public let execute: @Sendable (ActorForwardPairWire, ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire

    public init(execute: @escaping @Sendable (ActorForwardPairWire, ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire) {
        self.execute = execute
    }
}

/// 协调最多 100×10 个来源和目标配对。资源导入待处理时
/// 不会取消其他配对；任何配对的预留范围都不超过两个房间。
public struct ActorForwardingCoordinator: ForwardMessagesHandling {
    private let shardIDs: Set<String>
    private let directory: any ForwardRoomDirectory
    private let pairs: [String: ActorForwardPairPort]
    private let crossOwners: [String: any CrossOwnerForwarding]
    private let maximumTargetConcurrency: Int
    private let requiresImport: @Sendable (UserID, MessageForwardOperationID, ForwardMessageReference, RoomID, RoomShardRoute) async throws -> Bool
    private let deadline: @Sendable () -> ContinuousClock.Instant

    public init(shardID: String,
                directory: any ForwardRoomDirectory,
                pair: ActorForwardPairPort, crossOwner: any CrossOwnerForwarding,
                maximumTargetConcurrency: Int = 4,
                requiresImport: @escaping @Sendable (UserID, MessageForwardOperationID, ForwardMessageReference, RoomID, RoomShardRoute) async throws -> Bool = { _, _, _, _, _ in false },
                deadline: @escaping @Sendable () -> ContinuousClock.Instant) throws {
        try self.init(
            shardIDs: [shardID],
            directory: directory,
            pairs: [shardID: pair],
            crossOwners: [shardID: crossOwner],
            maximumTargetConcurrency: maximumTargetConcurrency,
            requiresImport: requiresImport,
            deadline: deadline
        )
    }

    public init(shardIDs: Set<String>,
                directory: any ForwardRoomDirectory,
                pairs: [String: ActorForwardPairPort],
                crossOwners: [String: any CrossOwnerForwarding],
                maximumTargetConcurrency: Int = 4,
                requiresImport: @escaping @Sendable (UserID, MessageForwardOperationID, ForwardMessageReference, RoomID, RoomShardRoute) async throws -> Bool = { _, _, _, _, _ in false },
                deadline: @escaping @Sendable () -> ContinuousClock.Instant) throws {
        guard !shardIDs.isEmpty,
              shardIDs.allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && pairs[$0] != nil
                      && crossOwners[$0] != nil
              }),
              (1...10).contains(maximumTargetConcurrency) else {
            throw RoomShardStorageRegistryError.invalidLocation
        }
        self.shardIDs = shardIDs
        self.directory = directory
        self.pairs = pairs
        self.crossOwners = crossOwners
        self.maximumTargetConcurrency = maximumTargetConcurrency
        self.requiresImport = requiresImport
        self.deadline = deadline
    }

    public func forward(actorUserID: UserID,
                        command: ForwardMessagesCommand) async throws -> [ForwardMessageResult] {
        let operationDeadline = deadline()
        guard ContinuousClock().now < operationDeadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        let targetCount = command.targetRoomIDs.count
        let routes = try await directory.existingRoutes(for: Set(command.sources.map(\.roomID) + command.targetRoomIDs))
        guard routes.values.allSatisfy({ shardIDs.contains($0.shardID) }) else {
            throw RoomShardStorageRegistryError.unknownShardID
        }
        var ordered = Array<ForwardMessageResult?>(repeating: nil,
            count: command.sources.count * targetCount)
        var pending = false, paused = false
        try await withThrowingTaskGroup(of: TargetResults.self) { group in
            var next = 0
            for _ in 0..<min(maximumTargetConcurrency, targetCount) {
                let index = next; next += 1
                group.addTask { try await forwardTarget(actor: actorUserID,
                    operation: command.operationID, sources: command.sources,
                    target: command.targetRoomIDs[index], index: index, routes: routes,
                    deadline: operationDeadline) }
            }
            while let completed = try await group.next() {
                pending = pending || completed.pending
                paused = paused || completed.paused
                for (sourceIndex, value) in completed.results.enumerated() {
                    ordered[sourceIndex * targetCount + completed.index] = value
                }
                if next < targetCount {
                    let index = next; next += 1
                    group.addTask { try await forwardTarget(actor: actorUserID,
                        operation: command.operationID, sources: command.sources,
                        target: command.targetRoomIDs[index], index: index, routes: routes,
                        deadline: operationDeadline) }
                }
            }
        }
        if paused { throw ForwardPendingError.paused }
        if pending { throw ForwardPendingError.pending }
        guard ordered.allSatisfy({ $0 != nil }) else {
            throw RoomShardRouteError.corruptPersistenceState
        }
        return ordered.compactMap { $0 }
    }

    private func forwardTarget(actor: UserID, operation: MessageForwardOperationID,
                               sources: [ForwardMessageReference], target: RoomID,
                               index: Int, routes: [RoomID: RoomShardRoute],
                               deadline operationDeadline: ContinuousClock.Instant) async throws -> TargetResults {
        var values: [ForwardMessageResult?] = []
        var pending = false, paused = false
        for source in sources {
            try Task.checkCancellation()
            guard ContinuousClock().now < operationDeadline else {
                throw RoomCallFailure.notAccepted(.deadlineExceeded)
            }
            guard let sourceRoute = routes[source.roomID], let targetRoute = routes[target] else {
                values.append(try failure(source, target: target, code: "NOT_FOUND"))
                continue
            }
            let isCrossShard = sourceRoute.shardID != targetRoute.shardID
            let needsCopy = isCrossShard
                ? true
                : (source.roomID == target ? false
                    : try await requiresImport(actor, operation, source, target, sourceRoute))
            let result: ForwardMessageResult
            if needsCopy {
                guard let crossOwner = crossOwners[sourceRoute.shardID] else {
                    throw RoomShardStorageRegistryError.unknownShardID
                }
                switch try await crossOwner.forward(actor: actor, operation: operation,
                    source: source, sourceRoute: sourceRoute, target: target,
                    targetRoute: targetRoute, deadline: operationDeadline) {
                case .completed(let value):
                    result = value
                case .pending(let isPaused):
                    values.append(nil)
                    pending = true
                    paused = paused || isPaused
                    continue
                }
            } else {
                guard let pair = pairs[sourceRoute.shardID] else {
                    throw RoomShardStorageRegistryError.unknownShardID
                }
                result = try await pair.execute(.init(actorUserID: actor, operationID: operation,
                    source: source, targetRoomID: target), operationDeadline).toDomain()
            }
            guard result.sourceMessageID == source.messageID, result.targetRoomID == target else {
                throw RoomShardRouteError.corruptPersistenceState
            }
            values.append(result)
        }
        return .init(index: index, results: values, pending: pending, paused: paused)
    }

    private func failure(_ source: ForwardMessageReference,
                         target: RoomID, code: String) throws -> ForwardMessageResult {
        try .init(sourceMessageID: source.messageID, targetRoomID: target,
                  messageID: nil, roomSequence: nil, errorCode: code)
    }

    private struct TargetResults: Sendable {
        let index: Int
        let results: [ForwardMessageResult?]
        let pending: Bool
        let paused: Bool
    }
}
