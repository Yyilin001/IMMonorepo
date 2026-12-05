import IMServerApplication
import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

/// 操作存储持有各自的提交边界。发送统一使用注入的权限准备器和房间生命周期，
/// 本适配器不打开外层事务。
struct PostgresRoomMessagingAdapter: RoomMessagingPersisting {
    private let token: RoomActivationToken
    private let sendOperations: PostgresMessageSendOperationStore?
    private let sendOperationOwnerBatcher: DurableSendOperationOwnerBatcher?
    private let directSendPreparation: RoomSendPreparation?
    private let mutations: PostgresMessageMutationOperationStore?
    private let capacityProfile: CapacityProfile
    private let maximumEditBytes: Int
    private let now: @Sendable () -> Date

    init(token: RoomActivationToken,
         capacityProfile: CapacityProfile,
         maximumEditBytes: Int, now: @escaping @Sendable () -> Date,
         mutations: PostgresMessageMutationOperationStore?,
         sendOperations: PostgresMessageSendOperationStore?,
         sendOperationOwnerBatcher: DurableSendOperationOwnerBatcher?,
         directSendPreparation: RoomSendPreparation?) throws {
        _ = try RoomActivationWriteScope(tokens: [token])
        guard sendOperations == nil
            ? (directSendPreparation == nil && sendOperationOwnerBatcher == nil)
            : (directSendPreparation != nil && sendOperationOwnerBatcher != nil) else {
            throw ActorContractError.invalidConfiguration("message send preparation and scheduler required")
        }
        self.token = token
        self.sendOperations = sendOperations
        self.sendOperationOwnerBatcher = sendOperationOwnerBatcher
        self.directSendPreparation = directSendPreparation
        self.mutations = mutations
        self.capacityProfile = capacityProfile
        self.maximumEditBytes = maximumEditBytes
        self.now = now
    }

    func execute(_ command: RoomMessagingCommand) async throws -> RoomMessagingResult {
        switch command {
        case .sendOperation(let value):
            let prepared = try await prepareSendOperationBatch([value], deadline: nil)
            let results = try await prepared.execute()
            guard results.count == 1, let result = results.first else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            return result
        case .recoverSendOperation(let value):
            guard let sendOperations else { throw RoomCallFailure.notAccepted(.invalidRequest) }
            return .sendOperation(try await sendOperations.recover(value, token: token))
        case .editOperation(let value):
            guard let mutations else { throw RoomCallFailure.notAccepted(.invalidRequest) }
            return .mutation(try await mutations.edit(value, token: token, capacityProfile: capacityProfile,
                eventID: .init(uuid: UUID()), now: now(), maximumUTF8Bytes: maximumEditBytes))
        case .withdrawOperation(let value):
            guard let mutations else { throw RoomCallFailure.notAccepted(.invalidRequest) }
            return .mutation(try await mutations.withdraw(value, token: token,
                capacityProfile: capacityProfile, eventID: .init(uuid: UUID()), now: now()))
        case .recoverMutation(let value):
            guard let mutations else { throw RoomCallFailure.notAccepted(.invalidRequest) }
            return .mutation(try await mutations.recover(value, token: token, now: now()))
        }
    }

    func prepareSendOperationBatch(_ commands: [MessageSendOperationCommand],
                                   deadline: ContinuousClock.Instant?) async throws -> PreparedRoomSendOperationBatch {
        SendPathTrace.current?.mark("persistence_prepare_enter")
        guard let batcher = sendOperationOwnerBatcher, let prepare = directSendPreparation else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        let startedAt = ContinuousClock.now
        let prepared = try await prepare(commands, token, deadline ?? RoomSQLDeadline.boundedTransactionDeadline())
        SendPathTrace.current?.record("permission_preparation", from: startedAt)
        let trace = SendPathTrace.current
        return .init {
            try await SendPathTrace.$current.withValue(trace) {
                return try await batcher.execute(prepared)
            }
        }
    }
}

public extension RoomMessagingExecutor {
    init(token: RoomActivationToken,
         capacityProfile: CapacityProfile,
         limits: MessageCommandLimits, maximumEditBytes: Int,
         now: @escaping @Sendable () -> Date = Date.init,
         mutations: PostgresMessageMutationOperationStore? = nil,
         sendOperations: PostgresMessageSendOperationStore? = nil,
         sendOperationOwnerBatcher: DurableSendOperationOwnerBatcher? = nil,
         directSendPreparation: RoomSendPreparation? = nil) throws {
        let adapter = try PostgresRoomMessagingAdapter(token: token,
            capacityProfile: capacityProfile,
            maximumEditBytes: maximumEditBytes, now: now, mutations: mutations,
            sendOperations: sendOperations,
            sendOperationOwnerBatcher: sendOperationOwnerBatcher,
            directSendPreparation: directSendPreparation)
        try self.init(token: token, persistence: adapter,
            limits: limits, maximumEditBytes: maximumEditBytes)
    }
}
