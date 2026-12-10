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
    private enum StepOutcome {
        case terminal
        case progressedMoreRemaining
        case blocked
    }

    @discardableResult
    public func runOnce(limit:Int=16) async throws -> Int {
        let due = try await store.dueCommands(limit:limit)
        var hasImmediateContinuation = false
        for command in due {
            try Task.checkCancellation()
            let shouldDefer: Bool
            do {
                switch try await advanceStep(command) {
                case .terminal:
                    shouldDefer = false
                case .progressedMoreRemaining:
                    shouldDefer = false
                    hasImmediateContinuation = true
                case .blocked:
                    shouldDefer = true
                }
            }
            catch is CancellationError { throw CancellationError() }
            catch {
                /* Unknown remains processing; the next bounded round checks original proofs. */
                shouldDefer = true
            }
            if shouldDefer {
                try await store.deferNextAction(command)
            }
        }
        if hasImmediateContinuation {
            wakeSignal?.notify()
        }
        return due.count
    }

    public func advance(_ command:ForwardPlanOperationCommand) async throws {
        _ = try await advanceStep(command)
    }

    private func advanceStep(_ command:ForwardPlanOperationCommand) async throws -> StepOutcome {
        guard case .processing(let progress)=try await store.recover(.init(command:command,action:.query)) else {
            return .terminal
        }
        let childIndex: UInt64
        let frozen: ForwardMessagesCommand
        let isCancelling: Bool
        if let active=progress.children.first(where:{if case .processing=$0.state { return true };return false}) {
            childIndex=active.index
            frozen=try command.childCommand(index:active.index)
            isCancelling=(progress.executionState == .cancelling)
        } else {
            guard progress.executionState != .cancelling,
                  progress.children.contains(where:{if case .pending=$0.state { return true };return false}) else {
                return .terminal
            }
            if let claimed=try await store.claimNext(command) {
                guard let matched=progress.children.first(where:{$0.operationID == claimed.operationID}) else {
                    throw ForwardPlanValidationError.invalidProgress
                }
                childIndex=matched.index
                frozen=claimed
                isCancelling=false
            } else {
                guard case .processing(let refreshed)=try await store.recover(.init(command:command,action:.query)),
                      let active=refreshed.children.first(where:{if case .processing=$0.state { return true };return false}) else {
                    return .terminal
                }
                childIndex=active.index
                frozen=try command.childCommand(index:active.index)
                isCancelling=(refreshed.executionState == .cancelling)
            }
        }
        guard let results=try await reconcile(command.actorUserID,frozen,isCancelling) else {
            return .blocked
        }
        let milliseconds=clock().timeIntervalSince1970*1000
        guard milliseconds.isFinite,milliseconds>0,milliseconds<Double(Int64.max) else { throw ForwardPlanValidationError.invalidReceipt }
        let receipt=try ForwardPlanChildReceipt(parentIdentity:command.identity,parentFingerprint:command.fingerprint,index:childIndex,operationID:frozen.operationID,outcome:.completed(results),resolvedAtMilliseconds:UInt64(milliseconds))
        let recorded=try await store.record(receipt,command:command)
        if case .processing=recorded {
            return .progressedMoreRemaining
        }
        return .terminal
    }
}
