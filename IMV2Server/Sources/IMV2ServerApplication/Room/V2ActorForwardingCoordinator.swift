import IMV2ServerContracts
import Foundation
import IMV2ActorContracts
import IMV2Core

/// 组合入口使用 R2 的规范预留协调器实现此端口，
/// 然后以两个精确令牌调用双房间领域执行器。
public struct V2ActorForwardPairPort: Sendable {
    public let execute: @Sendable (V2ActorForwardPairWire, ContinuousClock.Instant) async throws -> V2ActorForwardMessageResultWire

    public init(execute: @escaping @Sendable (V2ActorForwardPairWire, ContinuousClock.Instant) async throws -> V2ActorForwardMessageResultWire) {
        self.execute = execute
    }
}

/// 协调最多 100×10 个来源和目标配对。资源导入待处理时
/// 不会取消其他配对；任何配对的预留范围都不超过两个房间。
public struct V2ActorForwardingCoordinator: V2ForwardMessagesHandling {
    private let shardID: String
    private let directory: any V2ForwardRoomDirectory
    private let pair: V2ActorForwardPairPort
    private let crossOwner: any V2CrossOwnerForwarding
    private let maximumTargetConcurrency: Int
    private let requiresImport: @Sendable (UserID, MessageForwardOperationID, V2ForwardMessageReference, RoomID, V2RoomShardRoute) async throws -> Bool
    private let deadline: @Sendable () -> ContinuousClock.Instant

    public init(shardID: String,
                directory: any V2ForwardRoomDirectory,
                pair: V2ActorForwardPairPort, crossOwner: any V2CrossOwnerForwarding,
                maximumTargetConcurrency: Int = 4,
                requiresImport: @escaping @Sendable (UserID, MessageForwardOperationID, V2ForwardMessageReference, RoomID, V2RoomShardRoute) async throws -> Bool = { _, _, _, _, _ in false },
                deadline: @escaping @Sendable () -> ContinuousClock.Instant) throws {
        guard !shardID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...10).contains(maximumTargetConcurrency) else {
            throw V2RoomShardStorageRegistryError.invalidLocation
        }
        self.shardID = shardID
        self.directory = directory
        self.pair = pair; self.crossOwner = crossOwner
        self.maximumTargetConcurrency = maximumTargetConcurrency
        self.requiresImport = requiresImport
        self.deadline = deadline
    }

    public func forward(actorUserID: UserID,
                        command: V2ForwardMessagesCommand) async throws -> [V2ForwardMessageResult] {
        let operationDeadline = deadline()
        guard ContinuousClock().now < operationDeadline else {
            throw V2RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        let targetCount = command.targetRoomIDs.count
        let routes = try await directory.existingRoutes(for: Set(command.sources.map(\.roomID) + command.targetRoomIDs))
        guard routes.values.allSatisfy({ $0.shardID == shardID }) else {
            throw V2RoomShardStorageRegistryError.unknownShardID
        }
        var ordered = Array<V2ForwardMessageResult?>(repeating: nil,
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
        if paused { throw V2ForwardPendingError.paused }
        if pending { throw V2ForwardPendingError.pending }
        guard ordered.allSatisfy({ $0 != nil }) else {
            throw V2RoomShardRouteError.corruptPersistenceState
        }
        return ordered.compactMap { $0 }
    }

    private func forwardTarget(actor: UserID, operation: MessageForwardOperationID,
                               sources: [V2ForwardMessageReference], target: RoomID,
                               index: Int, routes: [RoomID: V2RoomShardRoute],
                               deadline operationDeadline: ContinuousClock.Instant) async throws -> TargetResults {
        var values: [V2ForwardMessageResult?] = []
        var pending = false, paused = false
        for source in sources {
            try Task.checkCancellation()
            guard ContinuousClock().now < operationDeadline else {
                throw V2RoomCallFailure.notAccepted(.deadlineExceeded)
            }
            guard let sourceRoute = routes[source.roomID], let targetRoute = routes[target] else {
                values.append(try failure(source, target: target, code: "NOT_FOUND"))
                continue
            }
            let needsCopy = source.roomID == target ? false
                : try await requiresImport(actor, operation, source, target, sourceRoute)
            let result: V2ForwardMessageResult
            if needsCopy {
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
                result = try await pair.execute(.init(actorUserID: actor, operationID: operation,
                    source: source, targetRoomID: target), operationDeadline).toDomain()
            }
            guard result.sourceMessageID == source.messageID, result.targetRoomID == target else {
                throw V2RoomShardRouteError.corruptPersistenceState
            }
            values.append(result)
        }
        return .init(index: index, results: values, pending: pending, paused: paused)
    }

    private func failure(_ source: V2ForwardMessageReference,
                         target: RoomID, code: String) throws -> V2ForwardMessageResult {
        try .init(sourceMessageID: source.messageID, targetRoomID: target,
                  messageID: nil, roomSequence: nil, errorCode: code)
    }

    private struct TargetResults: Sendable {
        let index: Int
        let results: [V2ForwardMessageResult?]
        let pending: Bool
        let paused: Bool
    }
}
