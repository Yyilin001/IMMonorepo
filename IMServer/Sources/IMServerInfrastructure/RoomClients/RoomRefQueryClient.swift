import IMServerApplication
import IMServerContracts
import Foundation
import IMActorContracts
import IMActorRuntime
import IMCore

/// 房间所有者负责的回执、日志、目录和恢复操作。
/// 用户自有的回执偏好与用户房间枚举仍使用各自端口。
public struct RoomRefQueryClient: Sendable,
    GatewayRoomMembershipDirectoryHandling, GroupRolePolicyBaselineReading,
    RoomStateReading, RoomLatestVisibleReading {
    private let caller: RoomRefUserCaller
    private let directory: RoomCoreCommands?
    private let maximumConcurrentRooms: Int

    public init(directory: RoomCoreCommands, callTimeout: Duration = .seconds(10),
                maximumConcurrentRooms: Int = 8) {
        precondition((1...100).contains(maximumConcurrentRooms))
        self.caller = .init(directory: directory, timeout: callTimeout)
        self.directory = directory
        self.maximumConcurrentRooms = maximumConcurrentRooms
    }

    init(caller: RoomRefUserCaller, maximumConcurrentRooms: Int = 8) {
        precondition((1...100).contains(maximumConcurrentRooms))
        self.caller = caller
        self.directory = nil
        self.maximumConcurrentRooms = maximumConcurrentRooms
    }

    public func recoverReadReceipt(_ request:ReadReceiptRecoveryRequest) async throws -> ReadReceiptRecoveryResult {
        guard case .receipt(let result) = try await caller.call(.receiptQuery(.recover(request)),actor:request.command.actorUserID),
              case .recovery(let value) = result else { throw RoomCallFailure.outcomeUnknown }
        switch value {
        case .originalReceipt(let receipt):guard receipt.validates(request.command) else { throw RoomCallFailure.outcomeUnknown }
        case .watermarkProof(let proof):guard proof.validates(request.command) else { throw RoomCallFailure.outcomeUnknown }
        default:break
        }
        return value
    }

    public func record(_ request: AuthenticatedReadReceipt) async throws -> ReadReceiptOutcome {
        let wire = try ActorRecordReadReceiptWire(request)
        guard case .receipt(let result) = try await caller.call(.receipt(.record(wire)), actor: request.actorUserID) else {
            throw RoomCallFailure.outcomeUnknown
        }
        switch result {
        case .record(let value):
            let outcome = try value.domainValue()
            switch outcome {
            case .recorded(let receipt), .idempotent(let receipt):
                guard receipt.roomID == request.roomID, receipt.userID == request.actorUserID else {
                    throw RoomCallFailure.outcomeUnknown
                }
            case .idempotencyConflict: break
            }
            return outcome
        case .recordFailure(.store(let failure)): throw failure.domainValue()
        case .recordFailure(.serverBusy): throw RoomReceiptAdmissionError.serverBusy
        default: throw RoomCallFailure.outcomeUnknown
        }
    }

    public var callTimeout: Duration { caller.timeout }

    public func states(keys: [RoomStateReadKey], deadline: ContinuousClock.Instant,
                       onSettled: @escaping @Sendable ([RoomStateReadKey: Result<RoomStateReadResult, any Error>]) async -> Void)
        async throws -> [RoomStateReadKey: Result<RoomStateReadResult, any Error>] {
        guard keys.count <= 128, Set(keys).count == keys.count, let directory else {
            throw RoomRecoveryReadError.invalidRequest
        }
        let queries = keys.map { ActorRoomRecoveryItemQuery(roomID: $0.roomID, actorUserID: $0.viewerUserID, kind: .state) }
        @Sendable func decoded(_ outcomes: [RoomRecoveryQueryOutcome]) -> [RoomStateReadKey: Result<RoomStateReadResult, any Error>] {
            Dictionary(uniqueKeysWithValues: outcomes.map { outcome in
                let key = RoomStateReadKey(roomID: outcome.query.roomID, viewerUserID: outcome.query.actorUserID)
                let value: Result<RoomStateReadResult, any Error>
                switch outcome.result {
                case .failure(let failure): value = .failure(failure)
                case .success(let response):
                    do {
                        guard case .recovery(.state(let wire)) = response else { throw ActorRoomRecoveryWireError.invalidResult }
                        let state = try wire.domainValue()
                        if case .state(let snapshot) = state, snapshot.roomID != key.roomID { throw ActorRoomRecoveryWireError.invalidResult }
                        value = .success(state)
                    } catch { value = .failure(error) }
                }
                return (key, value)
            })
        }
        let outcomes = try await directory.recoveryStates(queries, deadline: deadline) { values in
            await onSettled(decoded(values))
        }
        return decoded(outcomes)
    }

    func readerCandidates(roomID: RoomID, messageID: MessageID, actorUserID: UserID,
                          cursor: String?, pageSize: Int,
                          deadline: ContinuousClock.Instant) async throws -> GroupReadReceiptReaderCandidatePage {
        let query = try ActorReadReceiptReadersQueryWire(roomID: roomID, messageID: messageID,
            actorUserID: actorUserID, cursor: cursor, pageSize: pageSize)
        guard case .receipt(let result) = try await caller.call(
            .receiptQuery(.readerCandidates(query)), actor: actorUserID, deadline: deadline) else {
            throw ActorRoomReceiptWireError.invalidResult
        }
        switch result {
        case .readerCandidates(let value):
            guard value.roomID == roomID, value.messageID == messageID else { throw ActorRoomReceiptWireError.invalidResult }
            let page = try value.domainValue()
            guard page.candidates.count <= pageSize,
                  page.nextCursor == nil || (page.nextCursor != cursor && !page.candidates.isEmpty) else {
                throw ActorRoomReceiptWireError.invalidResult
            }
            return page
        case .readersFailure(let failure): throw failure.domainValue()
        default: throw ActorRoomReceiptWireError.invalidResult
        }
    }

    public func pull(roomID: RoomID, actorUserID: UserID,
                     afterRoomSequence: UInt64, pageSize: Int) async throws -> GroupEventLogPage {
        let query = try ActorRoomLogPullWire(roomID: roomID, actorUserID: actorUserID,
            afterRoomSequence: afterRoomSequence, pageSize: pageSize)
        guard case .roomLog(let result) = try await caller.call(.roomLog(.pull(query)), actor: actorUserID) else {
            throw GroupEventLogError.corruptPersistenceState
        }
        switch result {
        case .page(let value):
            guard value.roomID == roomID else { throw GroupEventLogError.corruptPersistenceState }
            return try value.domainValue()
        case .failure(let failure): throw failure.domainError()
        default: throw GroupEventLogError.corruptPersistenceState
        }
    }

    /// 订阅意向登记与通知投递属于独立的 Gateway 生命周期；
    /// 此处只证明资格并读取日志头。
    public func subscribeEligibility(roomID: RoomID, actorUserID: UserID) async throws -> GroupEventSubscription {
        let query = ActorRoomLogSubscribeWire(roomID: roomID, actorUserID: actorUserID)
        guard case .roomLog(let result) = try await caller.call(.roomLog(.subscribe(query)), actor: actorUserID) else {
            throw GroupEventLogError.corruptPersistenceState
        }
        switch result {
        case .subscription(let value):
            guard value.roomID == roomID else { throw GroupEventLogError.corruptPersistenceState }
            return try value.domainValue()
        case .failure(let failure): throw failure.domainError()
        default: throw GroupEventLogError.corruptPersistenceState
        }
    }

    public func list(_ request: RoomMembershipDirectoryRequest) async throws -> RoomMembershipDirectoryPage {
        let query = try ActorMembershipDirectoryQueryWire(request)
        guard case .directory(let result) = try await caller.call(.directory(.membership(query)), actor: request.actorUserID) else {
            throw RoomMembershipDirectoryError.corruptPersistenceState
        }
        switch result {
        case .membership(let value):
            guard value.roomID == request.roomID else { throw RoomMembershipDirectoryError.corruptPersistenceState }
            return try value.domainValue()
        case .membershipFailure(let failure): throw failure.domainValue()
        default: throw RoomMembershipDirectoryError.corruptPersistenceState
        }
    }

    public func readRolePolicyBaseline(roomID: RoomID, actorUserID: UserID) async throws -> GroupRolePolicyBaseline {
        let query = ActorRoleBaselineQueryWire(roomID: roomID, actorUserID: actorUserID)
        guard case .directory(let result) = try await caller.call(.directory(.roleBaseline(query)), actor: actorUserID) else {
            throw GroupRolePolicyBaselineError.corruptPersistenceState
        }
        switch result {
        case .roleBaseline(let value):
            guard value.roomID == roomID else { throw GroupRolePolicyBaselineError.corruptPersistenceState }
            return try value.domainValue()
        case .roleBaselineFailure(let failure): throw failure.domainValue()
        default: throw GroupRolePolicyBaselineError.corruptPersistenceState
        }
    }

    public func states(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomStateReadResult] {
        let values: [RoomID: RoomStateReadResult] = try await recovery(roomIDs: roomIDs, actorUserID: actorUserID, kind: .state,
                           onUnavailable: { .unavailable }, onRetry: { .retry }) { result in
            guard case .state(let value) = result else { throw ActorRoomRecoveryWireError.invalidResult }
            return try value.domainValue()
        }
        for (room, value) in values {
            if case .state(let snapshot) = value, snapshot.roomID != room {
                throw ActorRoomRecoveryWireError.invalidResult
            }
        }
        return values
    }

    public func latestVisible(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomLatestVisibleResult] {
        let values: [RoomID: RoomLatestVisibleResult] = try await recovery(roomIDs: roomIDs, actorUserID: actorUserID, kind: .latestVisible,
                           onUnavailable: { .unavailable }, onRetry: { .retry }) { result in
            guard case .latestVisible(let value) = result else { throw ActorRoomRecoveryWireError.invalidResult }
            return try value.domainValue()
        }
        for (room, value) in values {
            if case .snapshot(let snapshot) = value, snapshot.roomID != room {
                throw ActorRoomRecoveryWireError.invalidResult
            }
        }
        return values
    }

    private func recovery<Value: Sendable>(
        roomIDs: [RoomID], actorUserID: UserID, kind: ActorRoomRecoveryItemQuery.Kind,
        onUnavailable: @escaping @Sendable () -> Value,
        onRetry: @escaping @Sendable () -> Value,
        decode: @escaping @Sendable (ActorRoomRecoveryItemResult) throws -> Value
    ) async throws -> [RoomID: Value] {
        _ = try ActorRoomRecoveryBatchQueryWire(roomIDs: roomIDs, actorUserID: actorUserID)
        let deadline = ContinuousClock.now.advanced(by: caller.timeout)
        var values: [RoomID: Value] = [:]
        try await withThrowingTaskGroup(of: (RoomID, Value).self) { group in
            var next = 0
            func start(_ roomID: RoomID) {
                group.addTask {
                    let query = ActorRoomRecoveryItemQuery(roomID: roomID, actorUserID: actorUserID, kind: kind)
                    do {
                        let response = try await caller.call(.recovery(query), actor: actorUserID, deadline: deadline)
                        guard case .recovery(let result) = response else { throw ActorRoomRecoveryWireError.invalidResult }
                        if case .failure(let failure) = result { throw failure.domainValue() }
                        return (roomID, try decode(result))
                    } catch let failure as RoomCallFailure {
                        if case .notAccepted(.cancelled) = failure { throw CancellationError() }
                        switch failure {
                        case .notAccepted(.notFound), .notAccepted(.forbidden),
                             .rolledBack(.notFound), .rolledBack(.forbidden):
                            return (roomID, onUnavailable())
                        default: return (roomID, onRetry())
                        }
                    }
                }
            }
            while next < min(roomIDs.count, maximumConcurrentRooms) { start(roomIDs[next]); next += 1 }
            while let (roomID, value) = try await group.next() {
                values[roomID] = value
                if next < roomIDs.count { start(roomIDs[next]); next += 1 }
            }
        }
        guard values.count == roomIDs.count else { throw ActorRoomRecoveryWireError.invalidResult }
        return values
    }
}

/// 房间回执与用户偏好分别由不同物理节点负责。
public struct RoomRefReadReceiptClient: GatewayReadReceiptHandling {
    private let rooms: RoomRefQueryClient
    private let control: any ReadReceiptControlStore
    private let databaseWorkAdmission: DatabaseWorkAdmissionController?

    public init(rooms: RoomRefQueryClient, control: any ReadReceiptControlStore,
                databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.rooms = rooms
        self.control = control
        self.databaseWorkAdmission = databaseWorkAdmission
    }

    public func record(_ request: AuthenticatedReadReceipt) async throws -> ReadReceiptOutcome {
        try await rooms.record(request)
    }
    public func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID,
                 cursor: String?, pageSize: Int) async throws -> ReadReceiptReadersPage {
        guard (1...100).contains(pageSize) else { throw ReadReceiptStoreError.invalidRequest }
        let deadline = ContinuousClock.now.advanced(by: rooms.callTimeout)
        var scanCursor = cursor
        var readers: [ReadReceiptReader] = []
        var scanned = 0
        let maximumCandidates = max(100, pageSize * 10)
        repeat {
            try Task.checkCancellation()
            guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            let batchSize = min(100, pageSize - readers.count, maximumCandidates - scanned)
            let page = try await rooms.readerCandidates(roomID: roomID, messageID: messageID,
                actorUserID: actorUserID, cursor: scanCursor,
                pageSize: batchSize, deadline: deadline)
            scanned += page.candidates.count
            try Task.checkCancellation()
            guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            let candidateUserIDs = page.candidates.map(\.userID)
            let identities = try await withAdmittedRoomDatabaseWork(databaseWorkAdmission,
                workClass: .interactiveRead, callerDeadline: deadline) {
                try await control.visibleReaderIdentities(actorUserID: actorUserID,
                    candidateUserIDs: candidateUserIDs)
            }
            try Task.checkCancellation()
            guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            for candidate in page.candidates {
                if let identity = identities[candidate.userID] {
                    guard identity.userID == candidate.userID else {
                        throw ReadReceiptStoreError.corruptPersistenceState
                    }
                    readers.append(.init(userID: candidate.userID))
                }
            }
            scanCursor = page.nextCursor
        } while readers.count < pageSize && scanCursor != nil && scanned < maximumCandidates
        return try .init(roomID: roomID, messageID: messageID,
            readers: readers, nextCursor: scanCursor)
    }

}

extension RoomRefReadReceiptClient {
    // 物理宿主负责回执写入准入及其 SQL 批处理器。
    package var managesForegroundWriteAdmission: Bool { true }
}
