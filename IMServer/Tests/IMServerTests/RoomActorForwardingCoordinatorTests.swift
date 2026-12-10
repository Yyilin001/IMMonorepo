@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Synchronization
import Testing

@Suite("room actor forwarding coordinator")
struct RoomActorForwardingCoordinatorTests {
    @Test func colocatedResourceUsesDurableCopyButSameRoomKeepsPair() async throws {
        let actor = UserID(uuid: UUID()), room = RoomID(uuid: UUID()), target = RoomID(uuid: UUID())
        let source = try ForwardMessageReference(roomID: room, messageID: .init(uuid: UUID()), revision: .init(1))
        let seen = ForwardPairCalls(), checks = Mutex<Int>(0)
        let route = try RoomShardRoute(shardID: "same", epoch: 0)
        let coordinator = try ActorForwardingCoordinator(
            shardID: "same",
            directory: FrozenTestRoomRoutes(values: [room: route, target: route]), pair: .init { pair, _ in
                await seen.append(pair)
                return .init(sourceMessageID: pair.source.messageID, targetRoomID: pair.targetRoomID,
                    messageID: .init(uuid: UUID()), roomSequence: 1, errorCode: nil)
            }, crossOwner: ForwardPendingTarget(), requiresImport: { _, _, _, selected, _ in
                #expect(selected == target)
                checks.withLock { $0 += 1 }
                return true
            }, deadline: { .now + .seconds(5) })
        await #expect(throws: ForwardPendingError.pending) {
            _ = try await coordinator.forward(actorUserID: actor, command: .init(operationID: .init(uuid: UUID()),
                sources: [source], targetRoomIDs: [room, target]))
        }
        #expect(checks.withLock { $0 } == 1)
        #expect(await seen.values().map(\.targetRoomID) == [room])
    }

    @Test func resourceRoutingFailureNeverFallsBackToSharedReference() async throws {
        let room = RoomID(uuid: UUID()), target = RoomID(uuid: UUID()), seen = ForwardPairCalls()
        let route = try RoomShardRoute(shardID: "same", epoch: 0)
        let coordinator = try ActorForwardingCoordinator(
            shardID: "same",
            directory: FrozenTestRoomRoutes(values: [room: route, target: route]), pair: .init { pair, _ in
                await seen.append(pair)
                throw ForwardInboxError.corruptPersistenceState
            }, crossOwner: ForwardPendingTarget(), requiresImport: { _, _, _, _, _ in
                throw ResourceProviderError.temporarilyUnavailable
            }, deadline: { .now + .seconds(5) })
        await #expect(throws: ResourceProviderError.temporarilyUnavailable) {
            _ = try await coordinator.forward(actorUserID: .init(uuid: UUID()),
                command: .init(operationID: .init(uuid: UUID()), sources: [.init(roomID: room,
                    messageID: .init(uuid: UUID()), revision: .init(1))], targetRoomIDs: [target]))
        }
        #expect(await seen.values().isEmpty)
    }

    @Test func pendingImportDoesNotCancelSameRoomSibling() async throws {
        let actor = UserID(uuid: UUID())
        let sourceRoom = RoomID(uuid: UUID())
        let remote = RoomID(uuid: UUID())
        let source = ForwardMessageReference(roomID: sourceRoom,
            messageID: MessageID(uuid: UUID()), revision: try .init(1))
        let seen = ForwardPairCalls()
        let routes = FrozenTestRoomRoutes(values: [sourceRoom: try .init(shardID: "owner-a", epoch: 0),
                                                remote: try .init(shardID: "owner-a", epoch: 0)])
        let coordinator = try ActorForwardingCoordinator(shardID: "owner-a",
            directory: routes,
            pair: .init { pair, _ in
                await seen.append(pair)
                return .init(sourceMessageID: pair.source.messageID,
                    targetRoomID: pair.targetRoomID, messageID: MessageID(uuid: UUID()),
                    roomSequence: 3, errorCode: nil)
            }, crossOwner: ForwardPendingTarget(), requiresImport: { _, _, _, _, _ in true },
            deadline: { .now + .seconds(5) })
        let command = try ForwardMessagesCommand(operationID: .init(uuid: UUID()),
            sources: [source], targetRoomIDs: [remote, sourceRoom])
        await #expect(throws: ForwardPendingError.pending) {
            _ = try await coordinator.forward(actorUserID: actor, command: command)
        }
        let calls = await seen.values()
        #expect(calls.count == 1)
        #expect(calls[0].source.roomID == sourceRoom)
        #expect(calls[0].targetRoomID == sourceRoom)
    }

    @Test func eachPairKeepsSourceThenTargetOrder() async throws {
        let actor = UserID(uuid: UUID())
        let roomA = RoomID(uuid: UUID()), roomB = RoomID(uuid: UUID())
        let sourceA = ForwardMessageReference(roomID: roomA,
            messageID: MessageID(uuid: UUID()), revision: try .init(1))
        let sourceB = ForwardMessageReference(roomID: roomB,
            messageID: MessageID(uuid: UUID()), revision: try .init(2))
        let seen = ForwardPairCalls()
        let route = try RoomShardRoute(shardID: "owner-a", epoch: 0)
        let coordinator = try ActorForwardingCoordinator(
            shardID: "owner-a",
            directory: FrozenTestRoomRoutes(values: [roomA: route, roomB: route]),
            pair: .init { pair, _ in
                await seen.append(pair)
                return .init(sourceMessageID: pair.source.messageID,
                    targetRoomID: pair.targetRoomID, messageID: MessageID(uuid: UUID()),
                    roomSequence: 5, errorCode: nil)
            }, crossOwner: ForwardPendingTarget(),
            deadline: { .now + .seconds(5) })
        let results = try await coordinator.forward(actorUserID: actor,
            command: .init(operationID: .init(uuid: UUID()),
                sources: [sourceA, sourceB], targetRoomIDs: [roomB, roomA]))
        #expect(results.count == 4)
        #expect(results.map(\.sourceMessageID) == [sourceA.messageID, sourceA.messageID,
                                                      sourceB.messageID, sourceB.messageID])
        #expect(results.map(\.targetRoomID) == [roomB, roomA, roomB, roomA])
        #expect(await seen.values().count == 4)
    }

    @Test func allPairsShareTheOriginalDeadline() async throws {
        let room = RoomID(uuid: UUID()), actor = UserID(uuid: UUID())
        let sources = try (0..<3).map { _ in
            try ForwardMessageReference(roomID: room,
                messageID: MessageID(uuid: UUID()), revision: .init(1))
        }
        let deadlines = ForwardDeadlineCalls()
        let reads = Mutex<Int>(0)
        let coordinator = try ActorForwardingCoordinator(
            shardID: "a",
            directory: FrozenTestRoomRoutes(values: [room: .init(shardID: "a", epoch: 0)]),
            pair: .init { pair, deadline in
                await deadlines.append(deadline)
                return .init(sourceMessageID: pair.source.messageID,
                    targetRoomID: pair.targetRoomID, messageID: MessageID(uuid: UUID()),
                    roomSequence: 1, errorCode: nil)
            }, crossOwner: ForwardPendingTarget(), deadline: {
                reads.withLock { $0 += 1 }
                return .now + .seconds(5)
            })
        _ = try await coordinator.forward(actorUserID: actor,
            command: .init(operationID: .init(uuid: UUID()),
                sources: sources, targetRoomIDs: [room]))
        let values = await deadlines.values()
        #expect(values.count == 3 && values.allSatisfy { $0 == values[0] })
        #expect(reads.withLock { $0 } == 1)
    }

    @Test func multiShardRoutesSameShardToPairAndCrossShardToCrossOwner() async throws {
        let actor = UserID(uuid: UUID())
        let roomA1 = RoomID(uuid: UUID()), roomA2 = RoomID(uuid: UUID())
        let roomB1 = RoomID(uuid: UUID()), roomB2 = RoomID(uuid: UUID())
        let sourceA = ForwardMessageReference(roomID: roomA1, messageID: MessageID(uuid: UUID()), revision: try .init(1))
        let sourceB = ForwardMessageReference(roomID: roomB1, messageID: MessageID(uuid: UUID()), revision: try .init(1))
        let pairA = ForwardPairCalls(), pairB = ForwardPairCalls()
        let crossA = ForwardCrossCalls(), crossB = ForwardCrossCalls()
        let routes = FrozenTestRoomRoutes(values: [
            roomA1: try .init(shardID: "shard-a", epoch: 1),
            roomA2: try .init(shardID: "shard-a", epoch: 1),
            roomB1: try .init(shardID: "shard-b", epoch: 2),
            roomB2: try .init(shardID: "shard-b", epoch: 2)
        ])
        let coordinator = try ActorForwardingCoordinator(
            shardIDs: ["shard-a", "shard-b"],
            directory: routes,
            pairs: [
                "shard-a": .init { pair, _ in
                    await pairA.append(pair)
                    return .init(sourceMessageID: pair.source.messageID, targetRoomID: pair.targetRoomID,
                        messageID: MessageID(uuid: UUID()), roomSequence: 10, errorCode: nil)
                },
                "shard-b": .init { pair, _ in
                    await pairB.append(pair)
                    return .init(sourceMessageID: pair.source.messageID, targetRoomID: pair.targetRoomID,
                        messageID: MessageID(uuid: UUID()), roomSequence: 20, errorCode: nil)
                }
            ],
            crossOwners: [
                "shard-a": crossA,
                "shard-b": crossB
            ],
            requiresImport: { _, _, _, _, _ in false },
            deadline: { .now + .seconds(5) }
        )
        let results = try await coordinator.forward(actorUserID: actor,
            command: .init(operationID: .init(uuid: UUID()),
                sources: [sourceA, sourceB], targetRoomIDs: [roomA2, roomB2]))
        #expect(results.count == 4)
        #expect(results.allSatisfy { $0.errorCode == nil })
        #expect(await pairA.values().map(\.targetRoomID) == [roomA2])
        #expect(await pairB.values().map(\.targetRoomID) == [roomB2])
        #expect(await crossA.targets() == [roomB2])
        #expect(await crossB.targets() == [roomA2])
    }

    @Test func multiShardRejectsUnconfiguredShardBeforeAnyDispatch() async throws {
        let roomA = RoomID(uuid: UUID()), roomC = RoomID(uuid: UUID())
        let pairA = ForwardPairCalls()
        let coordinator = try ActorForwardingCoordinator(
            shardIDs: ["shard-a", "shard-b"],
            directory: FrozenTestRoomRoutes(values: [
                roomA: try .init(shardID: "shard-a", epoch: 1),
                roomC: try .init(shardID: "shard-c", epoch: 1)
            ]),
            pairs: [
                "shard-a": .init { pair, _ in
                    await pairA.append(pair)
                    return .init(sourceMessageID: pair.source.messageID, targetRoomID: pair.targetRoomID,
                        messageID: MessageID(uuid: UUID()), roomSequence: 1, errorCode: nil)
                },
                "shard-b": .init { pair, _ in
                    return .init(sourceMessageID: pair.source.messageID, targetRoomID: pair.targetRoomID,
                        messageID: MessageID(uuid: UUID()), roomSequence: 1, errorCode: nil)
                }
            ],
            crossOwners: [
                "shard-a": ForwardPendingTarget(),
                "shard-b": ForwardPendingTarget()
            ],
            deadline: { .now + .seconds(5) }
        )
        await #expect(throws: RoomShardStorageRegistryError.unknownShardID) {
            _ = try await coordinator.forward(actorUserID: .init(uuid: UUID()),
                command: .init(operationID: .init(uuid: UUID()),
                    sources: [.init(roomID: roomA, messageID: .init(uuid: UUID()), revision: .init(1))],
                    targetRoomIDs: [roomC]))
        }
        #expect(await pairA.values().isEmpty)
    }
}

private actor ForwardCrossCalls: CrossOwnerForwarding {
    private var seenTargets: [RoomID] = []
    func targets() -> [RoomID] { seenTargets }
    func forward(actor _: UserID, operation _: MessageForwardOperationID,
                 source: ForwardMessageReference, sourceRoute _: RoomShardRoute,
                 target: RoomID, targetRoute _: RoomShardRoute) async throws -> CrossOwnerForwardOutcome {
        seenTargets.append(target)
        return .completed(try .init(sourceMessageID: source.messageID, targetRoomID: target,
            messageID: MessageID(uuid: UUID()), roomSequence: 99, errorCode: nil))
    }
}

private actor ForwardPairCalls {
    private var pairs: [ActorForwardPairWire] = []
    func append(_ pair: ActorForwardPairWire) { pairs.append(pair) }
    func values() -> [ActorForwardPairWire] { pairs }
}

private actor ForwardDeadlineCalls {
    private var deadlines: [ContinuousClock.Instant] = []
    func append(_ value: ContinuousClock.Instant) { deadlines.append(value) }
    func values() -> [ContinuousClock.Instant] { deadlines }
}

private struct ForwardPendingTarget: CrossOwnerForwarding {
    func forward(actor _: UserID, operation _: MessageForwardOperationID,
                 source _: ForwardMessageReference, sourceRoute _: RoomShardRoute,
                 target _: RoomID, targetRoute _: RoomShardRoute) async throws -> CrossOwnerForwardOutcome {
        .pending(paused: false)
    }
}
