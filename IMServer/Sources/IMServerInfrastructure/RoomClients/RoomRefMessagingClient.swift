import IMServerApplication
import IMActorContracts
import IMActorRuntime
import IMCore

/// 传输边界保留客户端操作身份。接受 ID、服务端时刻、容量策略
/// 和所有 SQL 均由房间执行器负责。
public struct RoomRefMessagingClient: Sendable {
    typealias Invoke = @Sendable (RoomRequest, UserID, ContinuousClock.Instant) async throws -> RoomResponse
    private let invoke: Invoke
    private let callTimeout: ActorMilliseconds

    public init(directory: RoomCoreCommands, callTimeout: ActorMilliseconds) {
        self.init(callTimeout: callTimeout) { request, user, deadline in
            try await directory.call(request, principal: .user(user), deadline: deadline)
        }
    }

    init(callTimeout: ActorMilliseconds, invoke: @escaping Invoke) {
        self.callTimeout = callTimeout
        self.invoke = invoke
    }

    public var managesForegroundWriteAdmission: Bool { true }

    public func sendOperation(_ command:MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult {
        try await sendOperationCall(.sendOperation(command),identity:command.identity,fingerprint:command.fingerprint)
    }
    public func recoverSendOperation(_ request:MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult {
        return try await sendOperationCall(.recoverSendOperation(request),identity:request.identity,fingerprint:request.fingerprint)
    }
    private func sendOperationCall(_ command:RoomMessagingCommand,identity:OperationIdentity,fingerprint:OperationFingerprint) async throws -> MessageSendOperationRecoveryResult {
        guard case .sendOperation(let result)=try await call(command,actor:identity.accountID) else { throw RoomCallFailure.outcomeUnknown }
        if case .receipt(let receipt)=result,!receipt.validates(identity:identity,fingerprint:fingerprint) { throw RoomCallFailure.outcomeUnknown }
        if case .deferred(let hint)=result,!hint.validates(identity:identity,fingerprint:fingerprint) { throw RoomCallFailure.outcomeUnknown }
        return result
    }

    public func editOperation(_ command:MessageEditOperationCommand) async throws -> MessageMutationRecoveryResult {
        try await mutationCall(.editOperation(command),identity:command.identity,fingerprint:command.fingerprint)
    }
    public func withdrawOperation(_ command:MessageWithdrawalOperationCommand) async throws -> MessageMutationRecoveryResult {
        try await mutationCall(.withdrawOperation(command),identity:command.identity,fingerprint:command.fingerprint)
    }
    public func recoverMutation(_ request:MessageMutationRecoveryRequest) async throws -> MessageMutationRecoveryResult {
        try await mutationCall(.recoverMutation(request),identity:request.identity,fingerprint:request.fingerprint)
    }
    private func mutationCall(_ command:RoomMessagingCommand,identity:OperationIdentity,fingerprint:OperationFingerprint) async throws -> MessageMutationRecoveryResult {
        guard case .mutation(let result)=try await call(command,actor:identity.accountID) else { throw RoomCallFailure.outcomeUnknown }
        if case .receipt(let receipt)=result, !receipt.validates(identity:identity,fingerprint:fingerprint) { throw RoomCallFailure.outcomeUnknown }
        if case .deferred(let hint)=result,!hint.validates(identity:identity,fingerprint:fingerprint) { throw RoomCallFailure.outcomeUnknown }
        return result
    }

    private func call(_ command: RoomMessagingCommand, actor: UserID) async throws -> RoomMessagingResult {
        try Task.checkCancellation()
        let response: RoomResponse
        do {
            response = try await invoke(.messaging(command), actor, .now + callTimeout.duration)
        } catch let failure as RoomCallFailure {
            if case .notAccepted(.cancelled) = failure { throw CancellationError() }
            throw failure
        }
        guard case .messaging(let result) = response else { throw RoomCallFailure.outcomeUnknown }
        if case .failure(let failure) = result { throw failure.domainError() }
        return result
    }
}
