import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
import Synchronization

/// 轻量合并唤醒信号，避免转发计划恢复循环在空闲期高频轮询数据库，同时保证新提交立即唤醒。
public final class ForwardPlanWakeSignal: Sendable {
    private struct State {
        var pending = false
        var waiter: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())

    public init() {}

    public func notify() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                state.pending = false
                return waiter
            }
            state.pending = true
            return nil
        }
        waiter?.resume()
    }

    public func wait(upTo duration: Duration) async {
        let consumedImmediately = state.withLock { state -> Bool in
            if state.pending {
                state.pending = false
                return true
            }
            return false
        }
        if consumedImmediately || Task.isCancelled { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let resumeNow = self.state.withLock { state -> Bool in
                            if state.pending || Task.isCancelled {
                                state.pending = false
                                return true
                            }
                            state.waiter?.resume()
                            state.waiter = continuation
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                } onCancel: {
                    let waiter = self.state.withLock { state -> CheckedContinuation<Void, Never>? in
                        let current = state.waiter
                        state.waiter = nil
                        return current
                    }
                    waiter?.resume()
                }
            }
            group.addTask {
                try? await sleep(for: duration)
            }
            await group.next()
            group.cancelAll()
        }
    }
}

/// Account-side port: every preparation/query/close is a source RoomRef command.
/// Existing durable export delivery workers perform target-owner imports.
public struct OwnerAwareForwardPlanPort:Sendable {
    private let router:any RoomShardRouting
    private let execute:@Sendable (RoomForwardCommand,ContinuousClock.Instant) async throws -> RoomForwardResult
    public init(router:any RoomShardRouting,execute:@escaping @Sendable (RoomForwardCommand,ContinuousClock.Instant) async throws -> RoomForwardResult) { self.router=router;self.execute=execute }
    public func reconcile(actor:UserID,command:ForwardMessagesCommand,cancelling:Bool) async throws -> [ForwardPlanItemResult]? {
        let deadline=ContinuousClock.now + .seconds(10)
        guard let target=command.targetRoomIDs.first,command.targetRoomIDs.count==1 else { throw ForwardPlanValidationError.invalidPlan }
        var results:[ForwardPlanItemResult]=[]
        for source in command.sources {
            let pair=ActorForwardPairWire(actorUserID:actor,operationID:command.operationID,source:source,targetRoomID:target)
            var response=try await execute(.recoverExport(pair,action:cancelling ? .closeIfAbsent:.query),deadline)
            if case .unresolvedExport=response {
                do {
                    let targetRoute=try await router.route(for:target)
                    response=try await execute(.prepareExport(.init(actorUserID:actor,operationID:command.operationID,source:source,targetRoomID:target,targetShardID:targetRoute.shardID,targetEpoch:targetRoute.epoch)),deadline)
                } catch RoomShardRouteError.roomNotFound {
                    // A missing current route is not an original rejection. Ask source authority
                    // to close only if it can prove no export was handed to that target.
                    response=try await execute(.recoverExport(pair,action:.closeIfAbsent),deadline)
                }
            }
            if case .preparedExport(let export)=response {
                // Reconcile through target RoomRef even when a delivery job was paused or its ACK
                // was lost. The target inbox serializes this with the existing delivery worker.
                let imported=try await execute(.importExport(export),deadline)
                guard case .imported(let outcome)=imported else { throw ForwardPlanValidationError.invalidReceipt }
                if case .pending=outcome { continue }
                _=try await execute(.recordReceipt(.init(sourceRoomID:source.roomID,actorUserID:actor,exportID:export.intent.exportID,payloadDigest:export.digest,outcome:outcome)),deadline)
                response = .terminalExport(outcome)
            }
            guard case .terminalExport(let proof)=response else { continue }
            let outcome:ForwardPlanItemOutcome
            switch proof {
            case .accepted(let message,let sequence):outcome = .accepted(try .init(messageID:message,roomSequence:sequence))
            case .rejected(let code):
                let rejection:ForwardPlanItemRejection
                switch code {
                case "NOT_FOUND":rejection = .sourceUnavailable
                case "SOURCE_CHANGED":rejection = .sourceRevisionConflict
                case "MEDIA_UNAVAILABLE":rejection = .resourceUnavailable
                case "INVALID_ARGUMENT":rejection = .contentRejected
                case "CLOSED_BEFORE_EXECUTION":rejection = .closedBeforeExecution
                case "IDEMPOTENCY_CONFLICT":rejection = .identityConflict
                case "FORBIDDEN","DIRECT_MESSAGE_RESTRICTED","ACTOR_MUTED","ROOM_FROZEN":rejection = .permissionDenied
                case "TARGET_NOT_FOUND":rejection = .targetUnavailable
                default:throw ForwardPlanValidationError.invalidReceipt
                }
                outcome = .rejected(rejection)
            case .pending:continue
            }
            results.append(try .init(sourceMessageID:source.messageID,targetRoomID:target,outcome:outcome))
        }
        return results.count==command.sources.count ? results:nil
    }
}

public struct ForwardPlanService:Sendable {
    public let store:any ForwardPlanStoring
    private let reconcile:@Sendable (UserID,ForwardMessagesCommand,Bool) async throws -> [ForwardPlanItemResult]?
    private let clock:@Sendable () -> Date
    private let wakeSignal:ForwardPlanWakeSignal?
    public init(store:any ForwardPlanStoring,port:OwnerAwareForwardPlanPort,wakeSignal:ForwardPlanWakeSignal?=nil,clock:@escaping @Sendable () -> Date=Date.init) {
        self.init(store:store,reconcile: { try await port.reconcile(actor:$0,command:$1,cancelling:$2) },wakeSignal:wakeSignal,clock:clock)
    }
    public init(store:any ForwardPlanStoring,reconcile:@escaping @Sendable (UserID,ForwardMessagesCommand,Bool) async throws -> [ForwardPlanItemResult]?,wakeSignal:ForwardPlanWakeSignal?=nil,clock:@escaping @Sendable () -> Date=Date.init) {
        self.store=store;self.reconcile=reconcile;self.wakeSignal=wakeSignal;self.clock=clock
    }
    public func submit(_ command:ForwardPlanOperationCommand) async throws -> ForwardPlanRecoveryResult {
        do {
            let result = try await store.submit(command)
            if case .processing = result { wakeSignal?.notify() }
            return result
        }
        catch ForwardPlanStoreError.admissionUnavailable {
            return .deferred(try .init(identity:command.identity,fingerprint:command.fingerprint,reason:.admissionUnavailable,retryAfterMilliseconds:5000))
        }
    }
    public func recover(_ request:ForwardPlanRecoveryRequest) async throws -> ForwardPlanRecoveryResult {
        let result = try await store.recover(request)
        if request.action == .cancelRemaining, case .processing = result { wakeSignal?.notify() }
        return result
    }
    @discardableResult
    public func runOnce(limit:Int=16) async throws -> Int {
        let due = try await store.dueCommands(limit:limit)
        for command in due {
            try Task.checkCancellation()
            do { try await advance(command) }
            catch is CancellationError { throw CancellationError() }
            catch { /* Unknown remains processing; the next bounded round checks original proofs. */ }
            try await store.deferNextAction(command)
        }
        return due.count
    }
    public func advance(_ command:ForwardPlanOperationCommand) async throws {
        guard case .processing(var progress)=try await store.recover(.init(command:command,action:.query)) else { return }
        if !progress.children.contains(where:{if case .processing=$0.state { return true };return false}) {
            _=try await store.claimNext(command)
            guard case .processing(let claimed)=try await store.recover(.init(command:command,action:.query)) else { return }
            progress=claimed
        }
        guard let child=progress.children.first(where:{if case .processing=$0.state { return true };return false}) else { return }
        let frozen=try command.childCommand(index:child.index)
        guard let results=try await reconcile(command.actorUserID,frozen,progress.executionState == .cancelling) else { return }
        let milliseconds=clock().timeIntervalSince1970*1000
        guard milliseconds.isFinite,milliseconds>0,milliseconds<Double(Int64.max) else { throw ForwardPlanValidationError.invalidReceipt }
        let receipt=try ForwardPlanChildReceipt(parentIdentity:command.identity,parentFingerprint:command.fingerprint,index:child.index,operationID:frozen.operationID,outcome:.completed(results),resolvedAtMilliseconds:UInt64(milliseconds))
        _=try await store.record(receipt,command:command)
    }
}
