@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
import Foundation
import IMV2Core
import IMV2ActorContracts
import Testing
@testable import IMV2ServerInfrastructure

@Suite("Forward routing keeps one authoritative owner per pair")
struct V2ActorForwardRoutingTests {
    @Test("pending resource imports enqueue every target before returning retryable status", arguments: [false, true])
    func crossOwnerPending(paused: Bool) async throws {
        let sourceRoom = RoomID(uuid: UUID()), targets = (0..<4).map { _ in RoomID(uuid: UUID()) }
        var routes = [sourceRoom: "a"]; for target in targets { routes[target] = "a" }
        let cross = ForwardCrossRouteProbe(paused: paused)
        let service = try V2ActorForwardingCoordinator(shardID: "a", directory: ForwardRouteDirectory(routes),
            pair: .init { _, _ in
                Issue.record("Cross-owner work entered the local pair executor")
                throw ForwardRouteTestError.unavailable
            }, crossOwner: cross, maximumTargetConcurrency: 2, requiresImport: { _, _, _, _, _ in true }, deadline: { .now + .seconds(5) })
        let sources = try (0..<3).map { _ in try V2ForwardMessageReference(roomID: sourceRoom, messageID: .init(uuid: UUID()), revision: .init(1)) }
        let command = try V2ForwardMessagesCommand(operationID: .init(uuid: UUID()), sources: sources, targetRoomIDs: targets)
        let actor = UserID(uuid: UUID())
        await #expect(throws: paused ? V2ForwardPendingError.paused : V2ForwardPendingError.pending) {
            try await service.forward(actorUserID: actor, command: command)
        }
        #expect(await cross.calls == 12)
        await cross.complete()
        let completed = try await service.forward(actorUserID: actor, command: command)
        #expect(completed.map(\.sourceMessageID) == sources.flatMap { source in targets.map { _ in source.messageID } })
        #expect(completed.map(\.targetRoomID) == sources.flatMap { _ in targets })
        #expect(completed.allSatisfy { $0.errorCode == nil })
    }

    @Test("bounds target concurrency and preserves execution order within each target")
    func orderedTargets() async throws {
        let rooms = (0..<2).map { _ in RoomID(uuid: UUID()) }
        let targets = (0..<4).map { _ in RoomID(uuid: UUID()) }
        let router = ForwardRouteDirectory(Dictionary(uniqueKeysWithValues: (rooms + targets).map { ($0, "a") }))
        let monitor = ForwardRouteMonitor(), actor = UserID(uuid: UUID())
        let owner = ForwardRouteOwner(monitor: monitor)
        let service = try V2ActorForwardingCoordinator(shardID: "a", directory: router,
            pair: forwardRoutePairPort(owner), crossOwner: ForwardCrossRouteUnavailable(), maximumTargetConcurrency: 2,
            deadline: { .now + .seconds(5) })
        let sources = try [rooms[0], rooms[1], rooms[0]].map {
            V2ForwardMessageReference(roomID: $0, messageID: .init(uuid: UUID()), revision: try .init(7))
        }
        let command = try V2ForwardMessagesCommand(operationID: .init(uuid: UUID()), sources: sources, targetRoomIDs: targets)
        let results = try await service.forward(actorUserID: actor, command: command)
        #expect(results.map(\.sourceMessageID) == sources.flatMap { source in targets.map { _ in source.messageID } })
        #expect(results.map(\.targetRoomID) == sources.flatMap { _ in targets })
        #expect(results.allSatisfy { $0.errorCode == nil })
        #expect(await monitor.peak == 2)
        #expect(await router.reads == [Set(rooms + targets)])
        let calls = await owner.calls
        #expect(calls.allSatisfy { $0.actor == actor && $0.command.operationID == command.operationID })
        for target in targets {
            #expect(calls.filter { $0.command.targetRoomIDs == [target] }.flatMap { $0.command.sources } == sources)
        }
    }

    @Test("one missing room does not discard valid pairs or trigger an owner scan")
    func missingRoom() async throws {
        let command = try makeCommand()
        let missing = RoomID(uuid: UUID())
        let directory = ForwardRouteDirectory([command.sources[0].roomID: "a", command.targetRoomIDs[0]: "a"])
        let a = ForwardRouteOwner(monitor: ForwardRouteMonitor())
        let service = try V2ActorForwardingCoordinator(shardID: "a", directory: directory,
            pair: forwardRoutePairPort(a), crossOwner: ForwardCrossRouteUnavailable(),
            deadline: { .now + .seconds(5) })
        let partial = try V2ForwardMessagesCommand(operationID: command.operationID, sources: command.sources, targetRoomIDs: command.targetRoomIDs + [missing])
        let results = try await service.forward(actorUserID: .init(uuid: UUID()), command: partial)
        #expect(results.map(\.errorCode) == [nil, "NOT_FOUND"])
        #expect(await directory.reads == [Set([command.sources[0].roomID, command.targetRoomIDs[0], missing])])
        #expect(await a.calls.count == 1)
    }

    @Test("directory and owner failures never fall back to another database", arguments: [false, true])
    func noOwnerFallback(directoryFailure: Bool) async throws {
        let command = try makeCommand()
        let router = ForwardRouteDirectory([command.sources[0].roomID: "a", command.targetRoomIDs[0]: "a"], unavailable: directoryFailure)
        let a = ForwardRouteOwner(monitor: ForwardRouteMonitor(), unavailable: true)
        let service = try V2ActorForwardingCoordinator(shardID: "a", directory: router,
            pair: forwardRoutePairPort(a), crossOwner: ForwardCrossRouteUnavailable(),
            deadline: { .now + .seconds(5) })
        await #expect(throws: ForwardRouteTestError.unavailable) {
            try await service.forward(actorUserID: .init(uuid: UUID()), command: command)
        }
        #expect(await a.calls.count == (directoryFailure ? 0 : 1))
        #expect(await router.reads.count == 1)
    }

    @Test("an unconfigured persisted owner fails before any message store call")
    func unknownOwner() async throws {
        let base = try makeCommand(), foreign = RoomID(uuid: UUID())
        let command = try V2ForwardMessagesCommand(operationID: base.operationID, sources: base.sources,
            targetRoomIDs: base.targetRoomIDs + [foreign])
        let router = ForwardRouteDirectory([command.sources[0].roomID: "a", command.targetRoomIDs[0]: "a", foreign: "unconfigured"])
        let a = ForwardRouteOwner(monitor: ForwardRouteMonitor())
        let service = try V2ActorForwardingCoordinator(shardID: "a", directory: router,
            pair: forwardRoutePairPort(a), crossOwner: ForwardCrossRouteUnavailable(),
            deadline: { .now + .seconds(5) })
        await #expect(throws: V2RoomShardStorageRegistryError.unknownShardID) {
            try await service.forward(actorUserID: .init(uuid: UUID()), command: command)
        }
        #expect(await a.calls.isEmpty)
    }

    private func makeCommand() throws -> V2ForwardMessagesCommand {
        try .init(operationID: .init(uuid: UUID()), sources: [.init(roomID: .init(uuid: UUID()), messageID: .init(uuid: UUID()), revision: .init(1))], targetRoomIDs: [.init(uuid: UUID())])
    }

    @Test("cancelling the current coordinator joins its admitted pair task")
    func actorCoordinatorCancellation() async throws {
        let command = try makeCommand(), monitor = ForwardRouteMonitor()
        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { entered.continuation.finish() }
        let service = try V2ActorForwardingCoordinator(shardID: "a", directory: ForwardRouteDirectory([
            command.sources[0].roomID: "a", command.targetRoomIDs[0]: "a"]), pair: .init { _, _ in
                await monitor.enter()
                entered.continuation.yield(())
                do { try await Task.sleep(for: .seconds(5)) }
                catch { await monitor.leave(); throw error }
                await monitor.leave()
                Issue.record("Cancelled pair was allowed to finish")
                throw ForwardRouteTestError.unavailable
            }, crossOwner: ForwardCrossRouteUnavailable(), deadline: { .now + .seconds(10) })
        let task = Task { try await service.forward(actorUserID: .init(uuid: UUID()), command: command) }
        var signals = entered.stream.makeAsyncIterator()
        _ = await signals.next()
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled forwarding returned results") }
        catch is CancellationError { }
        #expect(await monitor.active == 0)
    }
}

private enum ForwardRouteTestError: Error { case unavailable }

private func forwardRoutePairPort(_ owner: ForwardRouteOwner) -> V2ActorForwardPairPort {
    .init { pair, _ in
        let command = try V2ForwardMessagesCommand(operationID: pair.operationID,
            sources: [pair.source], targetRoomIDs: [pair.targetRoomID])
        let results = try await owner.forward(actorUserID: pair.actorUserID, command: command)
        return .init(domain: try #require(results.first))
    }
}

private actor ForwardRouteDirectory: V2ForwardRoomDirectory {
    let directory: [RoomID: String]
    let unavailable: Bool
    private(set) var reads: [Set<RoomID>] = []
    init(_ directory: [RoomID: String], unavailable: Bool = false) { self.directory = directory; self.unavailable = unavailable }
    func existingRoutes(for roomIDs: Set<RoomID>) throws -> [RoomID: V2RoomShardRoute] {
        reads.append(roomIDs)
        if unavailable { throw ForwardRouteTestError.unavailable }
        return try directory.filter { roomIDs.contains($0.key) }.mapValues { try .init(shardID: $0, epoch: 3) }
    }
}

private actor ForwardRouteMonitor {
    private(set) var active = 0
    private(set) var peak = 0
    func enter() { active += 1; peak = max(peak, active) }
    func leave() { active -= 1 }
}

private actor ForwardRouteOwner {
    struct Call: Sendable { let actor: UserID; let command: V2ForwardMessagesCommand }
    let monitor: ForwardRouteMonitor
    let unavailable: Bool
    private(set) var calls: [Call] = []
    init(monitor: ForwardRouteMonitor, unavailable: Bool = false) { self.monitor = monitor; self.unavailable = unavailable }
    func forward(actorUserID: UserID, command: V2ForwardMessagesCommand) async throws -> [V2ForwardMessageResult] {
        calls.append(.init(actor: actorUserID, command: command))
        if unavailable { throw ForwardRouteTestError.unavailable }
        await monitor.enter()
        do { try await Task.sleep(for: .milliseconds(20)) }
        catch { await monitor.leave(); throw error }
        await monitor.leave()
        return try command.sources.flatMap { source in try command.targetRoomIDs.map { target in
            try .init(sourceMessageID: source.messageID, targetRoomID: target, messageID: source.messageID, roomSequence: 1, errorCode: nil)
        } }
    }
}

private struct ForwardCrossRouteUnavailable: V2CrossOwnerForwarding {
    func forward(actor: UserID, operation: MessageForwardOperationID, source: V2ForwardMessageReference,
        sourceRoute: V2RoomShardRoute, target: RoomID, targetRoute: V2RoomShardRoute) async throws -> V2CrossOwnerForwardOutcome {
        Issue.record("Unexpected resource import")
        throw ForwardRouteTestError.unavailable
    }
}

private actor ForwardCrossRouteProbe: V2CrossOwnerForwarding {
    let paused: Bool
    private(set) var calls = 0
    var completed = false
    init(paused: Bool) { self.paused = paused }
    func complete() { completed = true }
    func forward(actor: UserID, operation: MessageForwardOperationID, source: V2ForwardMessageReference,
                 sourceRoute: V2RoomShardRoute, target: RoomID, targetRoute: V2RoomShardRoute) async throws -> V2CrossOwnerForwardOutcome {
        calls += 1
        if !completed { return .pending(paused: paused) }
        return .completed(try .init(sourceMessageID: source.messageID, targetRoomID: target, messageID: source.messageID, roomSequence: 1, errorCode: nil))
    }
}
