import Foundation
import IMV2ActorContracts
import IMV2Core

/// Only the fixed Core constructs this object. The ready index belongs to the activation
/// host. The dictionary below contains in-flight storage lookups and no resident routes.
public actor V2RoomCoreAddressing {
    public typealias Host = V2RoomActivationHost<V2RoomRequest, V2RoomResponse>
    public typealias ReadReceipt = @Sendable (V2MessageSendOperationRecoveryRequest, V2RoomDataOwner, ContinuousClock.Instant) async throws -> V2MessageSendOperationRecoveryResult
    private let readReceipt: ReadReceipt
    private let host: Host
    private let owners: any V2RoomDataOwnerResolving
    private let limits: V2RoomRuntimeConfiguration
    private typealias Continuation = CheckedContinuation<V2RoomDataOwner, any Error>
    private struct Waiter {
        let reply: Continuation
        let timer: Task<Void, Never>
    }
    private struct Lookup {
        let task: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }
    private var lookups: [RoomID: Lookup] = [:]
    private var waiterCount = 0
    private var stopping = false

    public init(host: Host, owners: any V2RoomDataOwnerResolving, limits: V2RoomRuntimeConfiguration,
                readReceipt: @escaping ReadReceipt = { _, _, _ in throw V2RoomCallFailure.notAccepted(.unavailable) }) {
        self.readReceipt = readReceipt
        self.host = host
        self.owners = owners
        self.limits = limits
    }

    /// The authority fence is checked again when invoking the handle or claiming a reservation.
    public nonisolated func token(for room: RoomID, authorizedShards: Set<String>,
                                  deadline: ContinuousClock.Instant) async throws -> V2RoomActivationToken {
        try await handle(for: room, authorizedShards: authorizedShards, deadline: deadline).token
    }

    /// Return the authorized activation from the ready index itself. No room handle
    /// is cached by the caller or shared with a remote peer.
    package nonisolated(nonsending) func handle(for room: RoomID, authorizedShards: Set<String>,
        deadline: ContinuousClock.Instant) async throws -> V2RoomExecutionHandle<V2RoomRequest, V2RoomResponse> {
        guard !Task.isCancelled else { throw V2RoomCallFailure.notAccepted(.cancelled) }
        guard .now < deadline else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
        guard room.uuidValue != nil, !authorizedShards.isEmpty else { throw V2RoomCallFailure.notAccepted(.forbidden) }
        if let ready = host.localReadyHandle(for: room) {
            guard authorizedShards.contains(ready.token.owner.shardID) else { throw V2RoomCallFailure.notAccepted(.forbidden) }
            return ready
        }
        let owner = try await coldOwner(for: room, deadline: deadline)
        guard authorizedShards.contains(owner.shardID) else { throw V2RoomCallFailure.notAccepted(.forbidden) }
        let result = try await host.activate(roomID: room, owner: owner, deadline: deadline)
        switch result { case .ready(let token): return try host.executionHandle(token: token) }
    }

    /// A read of a committed operation runs under the authenticated Core service and
    /// never creates an execution lane. Explicit close remains an ordered write.
    public nonisolated func queryReceipt(_ request: V2MessageSendOperationRecoveryRequest,
        authorizedShards: Set<String>, deadline: ContinuousClock.Instant) async throws -> V2MessageSendOperationRecoveryResult {
        guard !Task.isCancelled, deadline > .now else {
            throw V2RoomCallFailure.notAccepted(Task.isCancelled ? .cancelled : .deadlineExceeded)
        }
        guard request.action == .query, case .room(let room) = request.identity.scope, room.uuidValue != nil,
              !authorizedShards.isEmpty else { throw V2RoomCallFailure.notAccepted(.invalidRequest) }
        let owner: V2RoomDataOwner
        if let ready = host.localReadyToken(for: room) { owner = ready.owner }
        else { owner = try await coldOwner(for: room, deadline: deadline) }
        guard authorizedShards.contains(owner.shardID) else { throw V2RoomCallFailure.notAccepted(.forbidden) }
        return try await readReceipt(request, owner, deadline)
    }

    private func coldOwner(for room: RoomID, deadline: ContinuousClock.Instant) async throws -> V2RoomDataOwner {
        guard !stopping else { throw V2RoomCallFailure.notAccepted(.retired) }
        if let token = host.localReadyToken(for: room) { return token.owner }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: Continuation) in
                guard !Task.isCancelled, .now < deadline else {
                    reply.resume(throwing: V2RoomCallFailure.notAccepted(Task.isCancelled ? .cancelled : .deadlineExceeded))
                    return
                }
                guard waiterCount < limits.maximumActivationWaitersPerHost,
                      (lookups[room]?.waiters.count ?? 0) < limits.maximumActivationWaitersPerRoom,
                      lookups[room] != nil || lookups.count < limits.maximumConcurrentResolutions else {
                    reply.resume(throwing: V2RoomCallFailure.notAccepted(.overloaded))
                    return
                }
                if lookups[room] == nil {
                    let task = Task { [owners] in
                        let value: Result<V2RoomDataOwner, V2RoomCallFailure>
                        do { value = .success(try await owners.owner(for: room)) }
                        catch V2RoomActorStateError.roomNotFound { value = .failure(.notAccepted(.notFound)) }
                        catch { value = .failure(.notAccepted(.unavailable)) }
                        self.settle(room, value)
                    }
                    lookups[room] = Lookup(task: task, waiters: [:])
                }
                let timer = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    self.detach(room, id, .deadlineExceeded)
                }
                lookups[room]?.waiters[id] = Waiter(reply: reply, timer: timer)
                waiterCount += 1
            }
        } onCancel: {
            Task { await self.detach(room, id, .cancelled) }
        }
    }

    private func detach(_ room: RoomID, _ id: UUID, _ reason: V2RoomFailureReason) {
        guard let waiter = lookups[room]?.waiters.removeValue(forKey: id) else { return }
        waiterCount -= 1
        waiter.timer.cancel()
        waiter.reply.resume(throwing: V2RoomCallFailure.notAccepted(reason))
        // A storage call can outlive its callers. Keep charging its slot until it returns.
    }

    private func settle(_ room: RoomID, _ result: Result<V2RoomDataOwner, V2RoomCallFailure>) {
        guard let lookup = lookups.removeValue(forKey: room) else { return }
        waiterCount -= lookup.waiters.count
        for waiter in lookup.waiters.values {
            waiter.timer.cancel()
            switch result {
            case .success(let owner): waiter.reply.resume(returning: owner)
            case .failure(let failure): waiter.reply.resume(throwing: failure)
            }
        }
    }

    package var pendingWork: (lookups: Int, waiters: Int) { (lookups.count, waiterCount) }

    public func stop() {
        stopping = true
        for room in Array(lookups.keys) {
            lookups[room]?.task.cancel()
            for id in lookups[room].map({ Array($0.waiters.keys) }) ?? [] { detach(room, id, .retired) }
        }
    }

    public func quiesce(deadline: ContinuousClock.Instant) async -> Bool {
        stop()
        // Drivers can finish after task cancellation. Each physical lookup keeps its
        // entry until settle runs, including when every logical caller has gone.
        while !lookups.isEmpty && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
        }
        return lookups.isEmpty
    }

}

extension V2RoomCoreAddressing {
    public nonisolated func recover(_ queries: [V2ActorRoomRecoveryItemQuery], authorizedShards: Set<String>,
                                    deadline: ContinuousClock.Instant) async -> [V2CoreRoomQueryReply] {
        guard queries.count <= 100 else {
            return queries.map { .init(query: $0, outcome: .failure(.notAccepted(.invalidRequest))) }
        }
        var ready: [V2RoomDataOwner: [IndexedItem]] = [:]
        var cold: [(Int, V2ActorRoomRecoveryItemQuery)] = []
        var answers = queries.map { V2CoreRoomQueryReply(query: $0, outcome: .failure(.notAccepted(.unavailable))) }
        for (index, query) in queries.enumerated() {
            guard let token = host.localReadyToken(for: query.roomID) else {
                cold.append((index, query))
                continue
            }
            guard authorizedShards.contains(token.owner.shardID) else {
                answers[index] = .init(query: query, outcome: .failure(.notAccepted(.forbidden)))
                continue
            }
            ready[token.owner, default: []].append((index, .init(token: token, query: query, deadline: deadline)))
        }
        // While cold rooms resolve, hot owners can already consume their SQL budget.
        async let hotAnswers = readGroups(ready, deadline: deadline)
        var restored: [V2RoomDataOwner: [IndexedItem]] = [:]
        await withTaskGroup(of: (Int, Result<V2RoomActivationToken, V2RoomCallFailure>).self) { group in
            for (index, query) in cold {
                group.addTask {
                    do { return (index, .success(try await self.token(for: query.roomID, authorizedShards: authorizedShards, deadline: deadline))) }
                    catch { return (index, .failure(error as? V2RoomCallFailure ?? .notAccepted(.unavailable))) }
                }
            }
            for await (index, result) in group {
                switch result {
                case .success(let token): restored[token.owner, default: []].append((index, .init(token: token, query: queries[index], deadline: deadline)))
                case .failure(let failure): answers[index] = .init(query: queries[index], outcome: .failure(failure))
                }
            }
        }
        async let coldAnswers = readGroups(restored, deadline: deadline)
        for (index, answer) in await hotAnswers + coldAnswers { answers[index] = answer }
        return answers
    }

    private typealias IndexedItem = (Int, V2RoomRecoveryBatchCallItem)

    private nonisolated func readGroups(_ groups: [V2RoomDataOwner: [IndexedItem]], deadline: ContinuousClock.Instant) async -> [(Int, V2CoreRoomQueryReply)] {
        await withTaskGroup(of: [(Int, V2CoreRoomQueryReply)].self) { group in
            var owners = groups.values.makeIterator(), result: [(Int, V2CoreRoomQueryReply)] = []
            // At most two SQL groups in each branch, four total per request.
            @Sendable func read(_ items: [IndexedItem]) async -> [(Int, V2CoreRoomQueryReply)] {
                let replies = await host.invokeRecoveryBatch(items: items.map(\.1), deadline: deadline)
                return zip(items, replies).compactMap { pair, reply -> (Int, V2CoreRoomQueryReply)? in
                    let (index, item) = pair
                    guard item.token == reply.token, item.query == reply.query else { return nil }
                    if case .result(.recovery(.state(.state(let state)))) = reply.outcome,
                       state.roomID != item.query.roomID || state.ownerEpoch != UInt64(item.token.owner.epoch) { return nil }
                    return (index, .init(query: item.query, outcome: reply.outcome))
                }
            }
            for _ in 0..<2 {
                if let items = owners.next() { group.addTask { await read(items) } }
            }
            while let part = await group.next() {
                result.append(contentsOf: part)
                if let items = owners.next() { group.addTask { await read(items) } }
            }
            return result
        }
    }

    public nonisolated func reservations(authorizedShards: Set<String>) -> V2RoomReservationOperations {
        .init(reserve: { [self] room, id, deadline in
            let token = try await token(for: room, authorizedShards: authorizedShards, deadline: deadline)
            return try await host.reserve(token: token, requestID: id, deadline: deadline)
        }, markDispatched: { [host] grant, deadline in
            guard deadline > .now else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
            try await host.markReservationDispatched(grant)
        }, abort: { [host] grant, _ in await host.abortReservation(grant) },
           finish: { [host] grant, completion, _ in await host.finishReservation(grant, completion: completion) })
    }
}
