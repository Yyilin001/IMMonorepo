import IMServerApplication
import IMServerContracts
import Crypto
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import IMRealtimeProtocol
import NIOCore
import PostgresNIO
import SQLKit

/// 已读回执存储。
///
/// 回执不代表确认了传输投递。该事务只推进明确的人工阅读状态，
/// 并记录其稳定的操作 ID。
public struct PostgresReadReceiptStore: ReadReceiptControlStore {
    let database: any Database
    private let projectionDelivery: any UserShardProjectionDelivering
    private let wakePublisher: any UserSyncWakePublishing

    public init(
        database: any Database,
        projectionDelivery: any UserShardProjectionDelivering,
        wakePublisher: any UserSyncWakePublishing = UserSyncWakeBroadcaster.shared
    ) {
        self.database = database
        self.projectionDelivery = projectionDelivery
        self.wakePublisher = wakePublisher
    }
    public func record(command: RecordReadReceiptCommand, now: Date) async throws -> ReadReceiptOutcome {
        try await record(command: command, activationScope: nil, timeouts: .default, now: now)
    }

    /// 虚拟 Actor 路径。每个事务（包括幂等重放）都会先获取规范房间锁，
    /// 再检查数据 Owner，最后才查看操作记录。物理激活由上层原生 Actor 校验。
    public func recordActivationValidated(
        command: RecordReadReceiptCommand, token: RoomActivationToken,
        now: Date, timeouts: RoomActivationSQLTimeouts = .default
    ) async throws -> ReadReceiptOutcome {
        guard token.roomID == command.roomID else { throw RoomActorStateError.activationChanged }
        return try await record(command: command, activationScope: try .init(tokens: [token]), timeouts: timeouts, now: now)
    }

    private func record(command: RecordReadReceiptCommand, activationScope: RoomActivationWriteScope?,
                        timeouts: RoomActivationSQLTimeouts, now: Date) async throws -> ReadReceiptOutcome {
        guard postgresTimestampCanEncode(now) else { throw ReadReceiptStoreError.corruptPersistenceState }
        let groupAttempt: GroupReadReceiptRecordingAttempt
        if let activationScope {
            let results = try await recordGroups([.init(command: command, now: now)],
                activationScope: activationScope, timeouts: timeouts)
            guard let first = results.first, results.count == 1 else {
                throw ReadReceiptStoreError.corruptPersistenceState
            }
            switch first {
            case .success(let value): groupAttempt = value
            case .failure(let error): throw error
            }
        } else {
            groupAttempt = try await recordGroup(command: command, now: now)
        }
        switch groupAttempt {
        case .handled(let outcome): return outcome
        case .notGroup: break
        }
        let attempt = RoomTransactionAttempt()
        let result: (
            outcome: ReadReceiptOutcome,
            projectionRecipient: UserID?,
            advancedWatermark: (sequence: Int64, recordedAt: Date)?
        )
        do {
            result = try await withRoomScopedTransaction(database: database,
                timeouts: timeouts, useRoomDeadline: activationScope != nil) { transaction in
                try await attempt.body {
                    guard let sql = transaction as? any SQLDatabase else { throw ReadReceiptStoreError.corruptPersistenceState }
                    let roomID = try persistenceUUID(command.roomID, invalid: ReadReceiptStoreError.corruptPersistenceState), userID = try persistenceUUID(command.actorUserID, invalid: ReadReceiptStoreError.corruptPersistenceState), operationID = try persistenceUUID(command.operationID, invalid: ReadReceiptStoreError.corruptPersistenceState)
                    if let activationScope {
                        try await requireRoomActivations(tokens: [try activationScope.token(for: roomID)],
                            sql: sql, timeouts: timeouts)
                    } else {
                        try await setRoomActivationSQLTimeouts(timeouts, sql: sql)
                    }
                    try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "read-receipt-operation:" + userID.uuidString.lowercased() + ":" + operationID.uuidString.lowercased()), 0))").run()
                    let requested = try persistenceSigned(command.readThroughRoomSequence, invalid: ReadReceiptStoreError.corruptPersistenceState)
                    // 即使已读游标未推进，也要匹配操作写入的时间戳精度。
                    guard let room = try await sql.raw("SELECT room_sequence, membership_revision, \(bind: now)::timestamptz AS recorded_at FROM im.rooms WHERE room_id = \(bind: roomID) FOR UPDATE").first(decoding: ReceiptRoomRow.self) else { throw ReadReceiptStoreError.roomNotFound }
                    guard room.roomSequence >= 0, Int64(command.readThroughRoomSequence) <= room.roomSequence else { throw ReadReceiptStoreError.roomSequenceNotFound }
                    let member = try await sql.raw("SELECT 1 AS exists FROM im.room_memberships WHERE room_id = \(bind: roomID) AND user_id = \(bind: userID) AND joined_revision <= \(bind: room.membershipRevision) AND (left_revision IS NULL OR left_revision > \(bind: room.membershipRevision))").first(decoding: ReceiptExistsRow.self)
                    guard member != nil else { throw ReadReceiptStoreError.actorNotMember }
                    if let prior = try await sql.raw("""
                        SELECT room_id, requested_room_sequence, resulting_room_sequence, recorded_at
                        FROM im.read_receipt_operations
                        WHERE user_id = \(bind: userID) AND operation_id = \(bind: operationID)
                        """).first(decoding: ReceiptOperationReplayRow.self) {
                        guard prior.roomID == roomID, prior.requestedSequence == requested else {
                            return (.idempotencyConflict, nil, nil)
                        }
                        guard postgresTimestampCanEncode(prior.recordedAt) else {
                            throw ReadReceiptStoreError.corruptPersistenceState
                        }
                        return (.idempotent(try ReadReceipt(roomID: command.roomID, userID: command.actorUserID,
                            readThroughRoomSequence: receiptUnsigned(prior.resultingSequence),
                            recordedAt: prior.recordedAt)), nil, nil)
                    }
                    let current = try await sql.raw("SELECT read_through_room_sequence FROM im.room_read_receipts WHERE room_id = \(bind: roomID) AND user_id = \(bind: userID) FOR UPDATE").first(decoding: ReceiptStateRow.self)?.sequence ?? 0
                    let resulting = max(current, requested)
                    if current == 0 {
                        try await sql.raw("INSERT INTO im.room_read_receipts (room_id, user_id, read_through_room_sequence, updated_at) VALUES (\(bind: roomID), \(bind: userID), \(bind: resulting), \(bind: now))").run()
                    } else if resulting > current {
                        try await sql.raw("UPDATE im.room_read_receipts SET read_through_room_sequence = \(bind: resulting), updated_at = \(bind: now) WHERE room_id = \(bind: roomID) AND user_id = \(bind: userID)").run()
                    }
                    let receipt = try ReadReceipt(roomID: command.roomID, userID: command.actorUserID, readThroughRoomSequence: receiptUnsigned(resulting), recordedAt: room.recordedAt)
                    let recipient = resulting > current
                        ? try await enqueueDirectReceiptCandidate(
                            roomID: roomID, readerID: userID, command: command, receipt: receipt, sourceEventID: operationID, now: now, sql: sql
                        )
                        : nil
                    // 读者自己的其他设备必须立刻知道已读到哪，才能在不拉取内容的
                    // 情况下清零未读。这是用户级状态，与对端可见性和已读回执偏好
                    // 无关，因此只要水位前进就写，不依赖上面是否产生对端投影。
                    let advancedWatermark: (sequence: Int64, recordedAt: Date)? =
                        resulting > current ? (resulting, room.recordedAt) : nil
                    if let advanced = advancedWatermark {
                        try await appendOwnReadWatermarkProjection(
                            recipientID: userID,
                            roomID: roomID,
                            sequence: advanced.sequence,
                            recordedAt: advanced.recordedAt,
                            sourceEventID: operationID,
                            now: now,
                            sql: sql
                        )
                    }
                    try await sql.raw("INSERT INTO im.read_receipt_operations (user_id, operation_id, room_id, requested_room_sequence, resulting_room_sequence, recorded_at, projection_recipient_user_id) VALUES (\(bind: userID), \(bind: operationID), \(bind: roomID), \(bind: requested), \(bind: resulting), \(bind: now), \(bind: recipient.flatMap { UUID(uuidString: $0.rawValue) }))").run()
                    return (.recorded(receipt), recipient, advancedWatermark)
                }
            }
        } catch { throw activationScope == nil ? attempt.classify(error) : error }
        return result.outcome
    }

    /// 只执行房间归属的群组回执图。
    ///
    /// 单聊房间会被上报给路由门面处理，而不在此处理，
    /// 因为单聊回执还会产生用户归属的对向投影。
    ///
    /// - Parameters:
    ///   - command: 记录已读回执的命令。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 群组回执记录尝试结果。
    /// - Throws: 时间戳无法编码或持久化状态损坏时抛出。
    public func recordGroup(
        command: RecordReadReceiptCommand,
        now: Date
    ) async throws -> GroupReadReceiptRecordingAttempt {
        let results = try await recordGroups([.init(command: command, now: now)])
        guard results.count == 1, let result = results.first else {
            throw ReadReceiptStoreError.corruptPersistenceState
        }
        switch result {
        case .success(let attempt): return attempt
        case .failure(let error): throw error
        }
    }

    public func recordBatch(
        _ requests: [ReadReceiptRecordRequest]
    ) async throws -> [ReadReceiptRecordResult] {
        try await recordBatch(requests, activationScope: nil, timeouts: .default)
    }

    public func recordBatchActivationValidated(
        _ requests: [ReadReceiptRecordRequest], scope: RoomActivationWriteScope,
        timeouts: RoomActivationSQLTimeouts = .default
    ) async throws -> [ReadReceiptRecordResult] {
        try await recordBatch(requests, activationScope: scope, timeouts: timeouts)
    }

    private func recordBatch(
        _ requests: [ReadReceiptRecordRequest], activationScope: RoomActivationWriteScope?,
        timeouts: RoomActivationSQLTimeouts
    ) async throws -> [ReadReceiptRecordResult] {
        let groupResults = try await recordGroups(requests,
            activationScope: activationScope, timeouts: timeouts)
        var results: [ReadReceiptRecordResult] = []
        results.reserveCapacity(requests.count)
        for (index, result) in groupResults.enumerated() {
            switch result {
            case .success(.handled(let outcome)):
                results.append(.success(outcome))
            case .success(.notGroup):
                do {
                    results.append(.success(try await record(command: requests[index].command,
                        activationScope: activationScope,
                        timeouts: timeouts, now: requests[index].now)))
                } catch let error as ReadReceiptStoreError {
                    results.append(.failure(error))
                }
            case .failure(let error):
                results.append(.failure(error))
            }
        }
        return results
    }

    public func recordGroups(
        _ requests: [ReadReceiptRecordRequest]
    ) async throws -> [GroupReadReceiptBatchResult] {
        try await recordGroups(requests, activationScope: nil)
    }

    private func recordGroups(
        _ requests: [ReadReceiptRecordRequest],
        activationScope: RoomActivationWriteScope?,
        timeouts: RoomActivationSQLTimeouts = .default
    ) async throws -> [GroupReadReceiptBatchResult] {
        guard !requests.isEmpty, requests.count <= 128 else {
            throw ReadReceiptStoreError.invalidRequest
        }
        let validIndices = requests.indices.filter { postgresTimestampCanEncode(requests[$0].now) }
        if validIndices.count != requests.count {
            // 移除无效时钟样本前，先保持批次的重复操作契约。
            // 只有有效日期才能进入 SQL 或 JSON 编码。
            let keys = try requests.map { request in
                GroupReceiptOperationKey(userID: try persistenceUUID(request.command.actorUserID, invalid: ReadReceiptStoreError.corruptPersistenceState),
                                         operationID: try persistenceUUID(request.command.operationID, invalid: ReadReceiptStoreError.corruptPersistenceState))
            }
            guard Set(keys).count == requests.count else { throw ReadReceiptStoreError.invalidRequest }
            var results = [GroupReadReceiptBatchResult](repeating: .failure(.corruptPersistenceState), count: requests.count)
            if !validIndices.isEmpty {
                let validResults = try await recordGroups(validIndices.map { requests[$0] },
                    activationScope: activationScope, timeouts: timeouts)
                for (index, result) in zip(validIndices, validResults) { results[index] = result }
            }
            return results
        }
        let inputs = try requests.enumerated().map { index, request in
            try GroupReceiptBatchInput(ordinal: index, request: request)
        }
        let operationKeys = Set(inputs.map { GroupReceiptOperationKey(
            userID: $0.userID,
            operationID: $0.operationID
        ) })
        guard operationKeys.count == inputs.count else {
            // 进程批处理器将并发重试放在不同轮次。
            // 此处拒绝无效的直接调用方，可避免主键记录重复，
            // 并保持逐条路径的重放语义。
            throw ReadReceiptStoreError.invalidRequest
        }
        let attempt = RoomTransactionAttempt()
        let rows: [GroupReceiptBatchRow]
        do {
            rows = try await withRoomScopedTransaction(database: database,
                timeouts: timeouts, useRoomDeadline: activationScope != nil) { transaction in
                try await attempt.body {
                    var activationValidity: [UUID: Bool]?
                    if let activationScope {
                        guard let sql = transaction as? any SQLDatabase else {
                            throw ReadReceiptStoreError.corruptPersistenceState
                        }
                        let tokens = try Set(inputs.map(\.roomID)).map { try activationScope.token(for: $0) }
                        // 保留逐项 ownerChanged 结果而不放宽成功记录：
                        // 取得所有规范锁后、读取任何咨询锁或重放记录前，
                        // 会检查精确令牌。
                        activationValidity = try await receiptActivationValidities(tokens: tokens,
                            sql: sql, timeouts: timeouts)
                    } else {
                        guard let sql = transaction as? any SQLDatabase else {
                            throw ReadReceiptStoreError.corruptPersistenceState
                        }
                        try await setRoomActivationSQLTimeouts(timeouts, sql: sql)
                    }
                    guard let postgres = transaction as? any PostgresDatabase else {
                        throw ReadReceiptStoreError.corruptPersistenceState
                    }
                    let validatedActivation = activationValidity
                    return try await postgres.withConnection { connection in
                        connection.eventLoop.makeFutureWithTask {
                            if validatedActivation == nil {
                                // 未绑定 activation 的领域调用仍按规范顺序
                                // 锁定房间，然后才接触操作锁。
                                let roomRows = try await connection.execute(GroupReceiptBatchRoomLockStatement(roomIDs: inputs.map(\.roomID)), logger: connection.logger)
                                for try await _ in roomRows {}
                            }
                            let lockRows = try await connection.execute(
                                GroupReceiptBatchLockStatement(inputs: inputs),
                                logger: connection.logger
                            )
                            var acquiredLockCount: Int64?
                            for try await row in lockRows { acquiredLockCount = row }
                            guard let acquiredLockCount, acquiredLockCount > 0 else {
                                throw ReadReceiptStoreError.corruptPersistenceState
                            }
                            var validatedInputs = inputs
                            for index in validatedInputs.indices {
                                if let validatedActivation {
                                    validatedInputs[index].ownerIsValid = validatedActivation[validatedInputs[index].roomID] == true
                                } else {
                                    // 房间缺失时保留既有的逐项领域结果。
                                    validatedInputs[index].ownerIsValid = true
                                }
                            }
                            let statement = try GroupReceiptBatchStatement(inputs: validatedInputs)
                            var decoded: [GroupReceiptBatchRow] = []
                            decoded.reserveCapacity(inputs.count)
                            let stream = try await connection.execute(
                                statement,
                                logger: connection.logger
                            )
                            for try await row in stream { decoded.append(row) }
                            var watermarkEntries: [GroupReceiptWatermarkOutboxEntry] = []
                            for row in decoded {
                                guard let watermarkOperationID = row.watermarkOperationID,
                                      let watermarkSequence = row.watermarkSequence,
                                      let watermarkUpdatedAt = row.watermarkUpdatedAt
                                else { continue }
                                guard validatedInputs.indices.contains(row.ordinal),
                                      watermarkSequence > 0,
                                      postgresTimestampCanEncode(watermarkUpdatedAt),
                                      let recordedAtMs = Int64(exactly: (watermarkUpdatedAt.timeIntervalSince1970 * 1_000).rounded(.down))
                                else {
                                    throw ReadReceiptStoreError.corruptPersistenceState
                                }
                                let input = validatedInputs[row.ordinal]
                                var watermark = IMPersonalOwnReadWatermarkPayload()
                                watermark.roomID = input.roomID.wireBytes
                                watermark.readThroughRoomSequence = UInt64(watermarkSequence)
                                watermark.recordedAtMs = recordedAtMs
                                var wire = IMPersonalSyncPayload()
                                wire.ownReadWatermark = watermark
                                let payloadBytes = try wire.serializedDeterministicData()
                                watermarkEntries.append(.init(
                                    userID: input.userID,
                                    sourceEventID: watermarkOperationID,
                                    payload: ByteBuffer(bytes: payloadBytes),
                                    createdAt: watermarkUpdatedAt,
                                    sourceRoomID: input.roomID
                                ))
                            }
                            if !watermarkEntries.isEmpty {
                                let outboxRows = try await connection.execute(
                                    GroupReceiptWatermarkOutboxStatement(entries: watermarkEntries),
                                    logger: connection.logger
                                )
                                var insertedCount: Int64?
                                for try await count in outboxRows { insertedCount = count }
                                guard insertedCount == Int64(watermarkEntries.count) else {
                                    throw ReadReceiptStoreError.corruptPersistenceState
                                }
                            }
                            return decoded
                        }
                    }.get()
                }
            }
        } catch { throw activationScope == nil ? attempt.classify(error) : error }
        guard rows.count == inputs.count,
              rows.enumerated().allSatisfy({ $0.offset == $0.element.ordinal })
        else { throw ReadReceiptStoreError.corruptPersistenceState }

        return try zip(requests, rows).map { request, row in
            switch row.status {
            case "recorded", "idempotent":
                guard let resulting = row.resultingSequence,
                      let recordedAt = row.recordedAt
                else { throw ReadReceiptStoreError.corruptPersistenceState }
                guard postgresTimestampCanEncode(recordedAt) else {
                    return .failure(.corruptPersistenceState)
                }
                let receipt = try ReadReceipt(
                    roomID: request.command.roomID,
                    userID: request.command.actorUserID,
                    readThroughRoomSequence: receiptUnsigned(resulting),
                    recordedAt: recordedAt
                )
                let outcome: ReadReceiptOutcome = row.status == "recorded"
                    ? .recorded(receipt)
                    : .idempotent(receipt)
                return .success(.handled(outcome))
            case "idempotency_conflict":
                return .success(.handled(.idempotencyConflict))
            case "not_group":
                return .success(.notGroup)
            case "owner_changed":
                return .failure(.ownerChanged)
            case "room_not_found":
                return .failure(.roomNotFound)
            case "room_sequence_not_found":
                return .failure(.roomSequenceNotFound)
            case "actor_not_member":
                return .failure(.actorNotMember)
            default:
                throw ReadReceiptStoreError.corruptPersistenceState
            }
        }
    }

    package func setAccountReadReceiptPreferences(command: SetReadReceiptPreferencesCommand, now: Date) async throws -> ReadReceiptPreferences {
        let (preferences, syncSequence) = try await database.transaction { transaction in
            try await applyAccountReadReceiptPreferencesWithSequence(command: command, transaction: transaction, now: now)
        }
        await wakePublisher.notifyCommitted(userID: command.actorUserID, highWatermark: syncSequence)
        return preferences
    }

    func applyAccountReadReceiptPreferences(command:SetReadReceiptPreferencesCommand,transaction:any Database,now:Date) async throws -> ReadReceiptPreferences {
        try await applyAccountReadReceiptPreferencesWithSequence(command: command, transaction: transaction, now: now).preferences
    }

    func applyAccountReadReceiptPreferencesWithSequence(command:SetReadReceiptPreferencesCommand,transaction:any Database,now:Date) async throws -> (preferences: ReadReceiptPreferences, syncSequence: UInt64) {
            guard let sql = transaction as? any SQLDatabase else { throw ReadReceiptStoreError.corruptPersistenceState }
            let actorID = try persistenceUUID(command.actorUserID, invalid: ReadReceiptStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: ReadReceiptStoreError.corruptPersistenceState)
            let lockKey = "read-receipt-preference:" + actorID.uuidString
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: lockKey), 0))").run()
            guard postgresTimestampCanEncode(now) else { throw ReadReceiptStoreError.corruptPersistenceState }
            let priorDirect = try await sql.raw("SELECT allows_direct_read_receipts FROM im.user_read_receipt_preferences WHERE user_id = \(bind: actorID) FOR UPDATE").first(decoding: ReceiptPreferenceStateRow.self)?.allowsDirect ?? true
            guard let version = try await sql.raw("""
                INSERT INTO im.user_read_receipt_preferences
                    (user_id, allows_direct_read_receipts, allows_group_read_receipts, preference_revision, updated_at)
                VALUES (\(bind: actorID), \(bind: command.allowsDirectReadReceipts),
                        \(bind: command.allowsGroupReadReceipts), 1, \(bind: now))
                ON CONFLICT (user_id) DO UPDATE SET
                    allows_direct_read_receipts = EXCLUDED.allows_direct_read_receipts,
                    allows_group_read_receipts = EXCLUDED.allows_group_read_receipts,
                    preference_revision = im.user_read_receipt_preferences.preference_revision + 1,
                    updated_at = EXCLUDED.updated_at
                WHERE im.user_read_receipt_preferences.preference_revision < \(bind: Int64.max)
                RETURNING preference_revision AS revision
                """).first(decoding: ReceiptPreferenceRevisionRow.self) else {
                throw ReadReceiptStoreError.corruptPersistenceState
            }
            let preferences=ReadReceiptPreferences(allowsDirectReadReceipts:command.allowsDirectReadReceipts,allowsGroupReadReceipts:command.allowsGroupReadReceipts,updatedAt:now)
            let syncSequence = try await appendPreferenceProjection(recipientID: actorID, sourceEventID: operationID, preferences: preferences, revision: version.revision, now: now, sql: sql)
            if priorDirect && !command.allowsDirectReadReceipts {
                // 私聊房间关系图无界。这里只提交持久化传播意图；
                // 由游标有界的工作器在请求路径之外生成并镜像双方墓碑。
                try await sql.raw("INSERT INTO im.read_receipt_preference_propagation_outbox (actor_user_id, operation_id, recorded_at, created_at) VALUES (\(bind: actorID), \(bind: operationID), \(bind: now), \(bind: now))").run()
            }
            return (preferences, syncSequence)
    }

    public func readerCandidates(
        roomID: RoomID,
        messageID: MessageID,
        actorUserID: UserID,
        cursor: String?,
        pageSize: Int
    ) async throws -> GroupReadReceiptReaderCandidatePage {
        guard (1 ... 100).contains(pageSize) else {
            throw ReadReceiptStoreError.invalidRequest
        }
        return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw ReadReceiptStoreError.corruptPersistenceState
            }
            let room = try persistenceUUID(roomID, invalid: ReadReceiptStoreError.corruptPersistenceState)
            let message = try persistenceUUID(messageID, invalid: ReadReceiptStoreError.corruptPersistenceState)
            let actor = try persistenceUUID(actorUserID, invalid: ReadReceiptStoreError.corruptPersistenceState)
            let context = try await receiptReaderContext(
                roomID: room, messageID: message, sql: sql
            )
            guard try await receiptActorIsMember(
                roomID: room, actorUserID: actor, context: context, sql: sql
            ) else { throw ReadReceiptStoreError.actorNotMember }
            let cursorValue = try cursor.map(receiptCursor)
            try validateReceiptCursor(
                cursorValue,
                roomID: room,
                messageID: message,
                actorUserID: actor,
                context: context
            )
            let rows = try await readReceiptCandidateRows(
                roomID: room,
                actorUserID: actor,
                context: context,
                after: cursorValue,
                limit: pageSize + 1,
                sql: sql
            )
            let pageRows = Array(rows.prefix(pageSize))
            let candidates = try pageRows.map {
                try GroupReadReceiptReaderCandidate(
                    userID: .init($0.userID.uuidString),
                    readThroughRoomSequence: receiptUnsigned(
                        $0.readThroughRoomSequence
                    )
                )
            }
            let next = rows.count > pageSize ? try receiptCursorString(
                roomID: room,
                messageID: message,
                actorUserID: actor,
                context: context,
                readThroughRoomSequence: pageRows.last!.readThroughRoomSequence,
                userID: pageRows.last!.userID
            ) : nil
            return .init(
                roomID: roomID,
                messageID: messageID,
                candidates: candidates,
                nextCursor: next
            )
        }
    }

    public func visibleReaderIdentities(
        actorUserID: UserID,
        candidateUserIDs: [UserID]
    ) async throws -> [UserID: PublicIdentity] {
        guard let sql = database as? any SQLDatabase else {
            throw ReadReceiptStoreError.corruptPersistenceState
        }
        let actor = try persistenceUUID(actorUserID, invalid: ReadReceiptStoreError.corruptPersistenceState)
        guard try await sql.raw("""
            SELECT 1 AS exists
            FROM im.public_user_profiles AS profile
            WHERE profile.user_id = \(bind: actor)
              AND profile.state = 'active'
              AND NOT EXISTS (
                  SELECT 1 FROM im.account_disables AS disabled
                  WHERE disabled.user_id = profile.user_id
              )
            """).first(decoding: ReceiptExistsRow.self) != nil
        else { throw ReadReceiptStoreError.actorNotMember }
        guard !candidateUserIDs.isEmpty else { return [:] }
        let values = try candidateUserIDs.map { try persistenceUUID($0, invalid: ReadReceiptStoreError.corruptPersistenceState) }
        let rows = try await sql.raw("""
            WITH requested AS (
                SELECT user_id
                FROM unnest(\(bind: values)::uuid[]) AS requested_ids(user_id)
            )
            SELECT profile.user_id,
                   profile.public_handle,
                   profile.display_name,
                   profile.account_kind
            FROM requested
            INNER JOIN im.public_user_profiles AS profile
              ON profile.user_id = requested.user_id
             AND profile.state = 'active'
            LEFT JOIN im.user_read_receipt_preferences AS preference
              ON preference.user_id = requested.user_id
            LEFT JOIN im.account_disables AS disabled
              ON disabled.user_id = requested.user_id
            WHERE disabled.user_id IS NULL
              AND COALESCE(preference.allows_group_read_receipts, TRUE)
            """).all(decoding: ReceiptVisibleIdentityRow.self)
        return try Dictionary(uniqueKeysWithValues: rows.map { row in
            let userID = try UserID(row.userID.uuidString)
            guard let accountKind = AccountKind(rawValue: row.accountKind)
            else { throw ReadReceiptStoreError.corruptPersistenceState }
            return (userID, try PublicIdentity(
                userID: userID,
                handle: .init(row.publicHandle),
                displayName: row.displayName,
                accountKind: accountKind
            ))
        })
    }

    public func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID, cursor: String?, pageSize: Int) async throws -> ReadReceiptReadersPage {
        guard (1 ... 100).contains(pageSize) else { throw ReadReceiptStoreError.invalidRequest }
        return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ReadReceiptStoreError.corruptPersistenceState }
            let room = try persistenceUUID(roomID, invalid: ReadReceiptStoreError.corruptPersistenceState)
            let message = try persistenceUUID(messageID, invalid: ReadReceiptStoreError.corruptPersistenceState)
            let actor = try persistenceUUID(actorUserID, invalid: ReadReceiptStoreError.corruptPersistenceState)
            guard let context = try await sql.raw("""
                SELECT message.room_sequence,
                       event.committed_membership_revision,
                       room.membership_revision AS current_membership_revision
                FROM im.messages AS message
                JOIN im.rooms AS room ON room.room_id = message.room_id
                JOIN im.room_events AS event
                  ON event.room_id = message.room_id
                 AND event.room_sequence = message.room_sequence
                 AND event.event_type = 'message.accepted'
                WHERE message.message_id = \(bind: message)
                  AND message.room_id = \(bind: room)
                  AND room.room_kind = 'group'
                FOR SHARE OF room
                """).first(decoding: ReceiptReaderContextRow.self)
            else { throw ReadReceiptStoreError.messageNotFound }
            guard context.messageRoomSequence > 0,
                  context.committedMembershipRevision >= 0,
                  context.currentMembershipRevision >= 0
            else { throw ReadReceiptStoreError.corruptPersistenceState }

            let membership = try await sql.raw("""
                SELECT 1 AS exists
                WHERE EXISTS (
                    SELECT 1 FROM im.room_memberships AS historical
                    WHERE historical.room_id = \(bind: room)
                      AND historical.user_id = \(bind: actor)
                      AND historical.joined_revision <= \(bind: context.committedMembershipRevision)
                      AND (historical.left_revision IS NULL OR historical.left_revision > \(bind: context.committedMembershipRevision))
                )
                  AND EXISTS (
                    SELECT 1 FROM im.room_memberships AS current
                    WHERE current.room_id = \(bind: room)
                      AND current.user_id = \(bind: actor)
                      AND current.joined_revision <= \(bind: context.currentMembershipRevision)
                      AND (current.left_revision IS NULL OR current.left_revision > \(bind: context.currentMembershipRevision))
                )
                  AND EXISTS (
                    SELECT 1 FROM im.public_user_profiles AS profile
                    WHERE profile.user_id = \(bind: actor)
                      AND profile.state = 'active'
                      AND NOT EXISTS (
                          SELECT 1 FROM im.account_disables AS disabled
                          WHERE disabled.user_id = profile.user_id
                      )
                )
                """).first(decoding: ReceiptExistsRow.self)
            guard membership != nil else { throw ReadReceiptStoreError.actorNotMember }
            let cursorValue = try cursor.map(receiptCursor)
            if let cursorValue {
                guard cursorValue.version == 3,
                      cursorValue.roomID == room,
                      cursorValue.messageID == message,
                      cursorValue.actorUserID == actor,
                      cursorValue.messageRoomSequence == context.messageRoomSequence,
                      cursorValue.committedMembershipRevision == context.committedMembershipRevision
                else { throw ReadReceiptStoreError.invalidRequest }
            }
            let rows: [ReceiptReaderRow]
            if let cursorValue {
                rows = try await readReceiptReaders(
                    roomID: room,
                    actorUserID: actor,
                    context: context,
                    after: cursorValue,
                    limit: pageSize + 1,
                    sql: sql
                )
            } else {
                rows = try await readReceiptReaders(
                    roomID: room,
                    actorUserID: actor,
                    context: context,
                    after: nil,
                    limit: pageSize + 1,
                    sql: sql
                )
            }
            let pageRows = Array(rows.prefix(pageSize))
            let readers = try pageRows.map { row in
                ReadReceiptReader(userID: try UserID(row.userID.uuidString))
            }
            let next = rows.count > pageSize ? try receiptCursorString(
                roomID: room,
                messageID: message,
                actorUserID: actor,
                context: context,
                readThroughRoomSequence: pageRows.last!.readThroughRoomSequence,
                userID: pageRows.last!.userID
            ) : nil
            return try .init(
                roomID: roomID,
                messageID: messageID,
                readers: readers,
                nextCursor: next
            )
        }
    }

    private func readReceiptReaders(
        roomID: UUID,
        actorUserID: UUID,
        context: ReceiptReaderContextRow,
        after cursor: ReceiptCursor?,
        limit: Int,
        sql: any SQLDatabase
    ) async throws -> [ReceiptReaderRow] {
        if let cursor {
            return try await sql.raw("""
                SELECT receipt.user_id,
                       receipt.read_through_room_sequence
                FROM im.room_read_receipts AS receipt
                LEFT JOIN im.user_read_receipt_preferences AS preference
                  ON preference.user_id = receipt.user_id
                JOIN im.public_user_profiles AS profile
                  ON profile.user_id = receipt.user_id
                 AND profile.state = 'active'
                WHERE receipt.room_id = \(bind: roomID)
                  AND receipt.user_id <> \(bind: actorUserID)
                  AND receipt.read_through_room_sequence >= \(bind: context.messageRoomSequence)
                  AND COALESCE(preference.allows_group_read_receipts, TRUE)
                  AND NOT EXISTS (
                      SELECT 1 FROM im.account_disables AS disabled
                      WHERE disabled.user_id = receipt.user_id
                  )
                  AND EXISTS (
                      SELECT 1 FROM im.room_memberships AS historical
                      WHERE historical.room_id = receipt.room_id
                        AND historical.user_id = receipt.user_id
                        AND historical.joined_revision <= \(bind: context.committedMembershipRevision)
                        AND (historical.left_revision IS NULL OR historical.left_revision > \(bind: context.committedMembershipRevision))
                  )
                  AND EXISTS (
                      SELECT 1 FROM im.room_memberships AS current
                      WHERE current.room_id = receipt.room_id
                        AND current.user_id = receipt.user_id
                        AND current.joined_revision <= \(bind: context.currentMembershipRevision)
                        AND (current.left_revision IS NULL OR current.left_revision > \(bind: context.currentMembershipRevision))
                  )
                  AND (receipt.read_through_room_sequence, receipt.user_id) < (
                      \(bind: cursor.readThroughRoomSequence), \(bind: cursor.userID)
                  )
                ORDER BY receipt.read_through_room_sequence DESC, receipt.user_id DESC
                LIMIT \(bind: limit)
                """).all(decoding: ReceiptReaderRow.self)
        }
        return try await sql.raw("""
            SELECT receipt.user_id,
                   receipt.read_through_room_sequence
            FROM im.room_read_receipts AS receipt
            LEFT JOIN im.user_read_receipt_preferences AS preference
              ON preference.user_id = receipt.user_id
            JOIN im.public_user_profiles AS profile
              ON profile.user_id = receipt.user_id
             AND profile.state = 'active'
            WHERE receipt.room_id = \(bind: roomID)
              AND receipt.user_id <> \(bind: actorUserID)
              AND receipt.read_through_room_sequence >= \(bind: context.messageRoomSequence)
              AND COALESCE(preference.allows_group_read_receipts, TRUE)
              AND NOT EXISTS (
                  SELECT 1 FROM im.account_disables AS disabled
                  WHERE disabled.user_id = receipt.user_id
              )
              AND EXISTS (
                  SELECT 1 FROM im.room_memberships AS historical
                  WHERE historical.room_id = receipt.room_id
                    AND historical.user_id = receipt.user_id
                    AND historical.joined_revision <= \(bind: context.committedMembershipRevision)
                    AND (historical.left_revision IS NULL OR historical.left_revision > \(bind: context.committedMembershipRevision))
              )
              AND EXISTS (
                  SELECT 1 FROM im.room_memberships AS current
                  WHERE current.room_id = receipt.room_id
                    AND current.user_id = receipt.user_id
                    AND current.joined_revision <= \(bind: context.currentMembershipRevision)
                    AND (current.left_revision IS NULL OR current.left_revision > \(bind: context.currentMembershipRevision))
              )
            ORDER BY receipt.read_through_room_sequence DESC, receipt.user_id DESC
            LIMIT \(bind: limit)
            """).all(decoding: ReceiptReaderRow.self)
    }

    private func receiptReaderContext(
        roomID: UUID,
        messageID: UUID,
        sql: any SQLDatabase
    ) async throws -> ReceiptReaderContextRow {
        guard let context = try await sql.raw("""
            SELECT message.room_sequence,
                   event.committed_membership_revision,
                   room.membership_revision AS current_membership_revision
            FROM im.messages AS message
            JOIN im.rooms AS room ON room.room_id = message.room_id
            JOIN im.room_events AS event
              ON event.room_id = message.room_id
             AND event.room_sequence = message.room_sequence
             AND event.event_type = 'message.accepted'
            WHERE message.message_id = \(bind: messageID)
              AND message.room_id = \(bind: roomID)
              AND room.room_kind = 'group'
            FOR SHARE OF room
            """).first(decoding: ReceiptReaderContextRow.self)
        else { throw ReadReceiptStoreError.messageNotFound }
        guard context.messageRoomSequence > 0,
              context.committedMembershipRevision >= 0,
              context.currentMembershipRevision >= 0
        else { throw ReadReceiptStoreError.corruptPersistenceState }
        return context
    }

    private func receiptActorIsMember(
        roomID: UUID,
        actorUserID: UUID,
        context: ReceiptReaderContextRow,
        sql: any SQLDatabase
    ) async throws -> Bool {
        try await sql.raw("""
            SELECT 1 AS exists
            WHERE EXISTS (
                SELECT 1 FROM im.room_memberships AS historical
                WHERE historical.room_id = \(bind: roomID)
                  AND historical.user_id = \(bind: actorUserID)
                  AND historical.joined_revision <= \(bind: context.committedMembershipRevision)
                  AND (historical.left_revision IS NULL OR historical.left_revision > \(bind: context.committedMembershipRevision))
            )
              AND EXISTS (
                SELECT 1 FROM im.room_memberships AS current
                WHERE current.room_id = \(bind: roomID)
                  AND current.user_id = \(bind: actorUserID)
                  AND current.joined_revision <= \(bind: context.currentMembershipRevision)
                  AND (current.left_revision IS NULL OR current.left_revision > \(bind: context.currentMembershipRevision))
            )
            """).first(decoding: ReceiptExistsRow.self) != nil
    }

    private func validateReceiptCursor(
        _ cursor: ReceiptCursor?,
        roomID: UUID,
        messageID: UUID,
        actorUserID: UUID,
        context: ReceiptReaderContextRow
    ) throws {
        guard let cursor else { return }
        guard cursor.version == 3,
              cursor.roomID == roomID,
              cursor.messageID == messageID,
              cursor.actorUserID == actorUserID,
              cursor.messageRoomSequence == context.messageRoomSequence,
              cursor.committedMembershipRevision == context.committedMembershipRevision
        else { throw ReadReceiptStoreError.invalidRequest }
    }

    private func readReceiptCandidateRows(
        roomID: UUID,
        actorUserID: UUID,
        context: ReceiptReaderContextRow,
        after cursor: ReceiptCursor?,
        limit: Int,
        sql: any SQLDatabase
    ) async throws -> [ReceiptReaderCandidateRow] {
        let cursorPredicate: SQLQueryString = if let cursor {
            """
              AND (receipt.read_through_room_sequence, receipt.user_id) < (
                    \(bind: cursor.readThroughRoomSequence), \(bind: cursor.userID)
                  )
            """
        } else {
            ""
        }
        return try await sql.raw("""
            SELECT receipt.user_id,
                   receipt.read_through_room_sequence
            FROM im.room_read_receipts AS receipt
            WHERE receipt.room_id = \(bind: roomID)
              AND receipt.user_id <> \(bind: actorUserID)
              AND receipt.read_through_room_sequence >= \(bind: context.messageRoomSequence)
              AND EXISTS (
                  SELECT 1 FROM im.room_memberships AS historical
                  WHERE historical.room_id = receipt.room_id
                    AND historical.user_id = receipt.user_id
                    AND historical.joined_revision <= \(bind: context.committedMembershipRevision)
                    AND (historical.left_revision IS NULL OR historical.left_revision > \(bind: context.committedMembershipRevision))
              )
              AND EXISTS (
                  SELECT 1 FROM im.room_memberships AS current
                  WHERE current.room_id = receipt.room_id
                    AND current.user_id = receipt.user_id
                    AND current.joined_revision <= \(bind: context.currentMembershipRevision)
                    AND (current.left_revision IS NULL OR current.left_revision > \(bind: context.currentMembershipRevision))
              )
            \(cursorPredicate)
            ORDER BY receipt.read_through_room_sequence DESC, receipt.user_id DESC
            LIMIT \(bind: limit)
            """).all(decoding: ReceiptReaderCandidateRow.self)
    }

    private func enqueueDirectReceiptCandidate(roomID: UUID, readerID: UUID, command: RecordReadReceiptCommand, receipt: ReadReceipt, sourceEventID: UUID, now: Date, sql: any SQLDatabase) async throws -> UserID? {
        guard let peer = try await sql.raw("SELECT CASE WHEN lower_user_id = \(bind: readerID) THEN higher_user_id ELSE lower_user_id END AS user_id FROM im.direct_room_pairs WHERE room_id = \(bind: roomID) AND (lower_user_id = \(bind: readerID) OR higher_user_id = \(bind: readerID))").first(decoding: ReceiptPeerRow.self) else {
            throw ReadReceiptStoreError.corruptPersistenceState
        }
        // 隐私决策属于控制侧权威。房间事务只保存候选项；
        // 目标投递会解析双方当前的偏好。
        _ = try persistenceSigned(receipt.readThroughRoomSequence, invalid: ReadReceiptStoreError.corruptPersistenceState)
        guard let recordedAtMs = try? gatewayMilliseconds(receipt.recordedAt) else {
            throw ReadReceiptStoreError.corruptPersistenceState
        }
        var candidate = IMDirectReadReceiptCandidatePayload()
        candidate.roomID = roomID.wireBytes
        candidate.readerUserID = readerID.wireBytes
        candidate.readThroughRoomSequence = receipt.readThroughRoomSequence
        candidate.recordedAtMs = recordedAtMs
        var wire = IMPersonalSyncPayload()
        wire.directReadReceiptCandidate = candidate
        let payloadData = try wire.serializedDeterministicData()
        try await sql.raw("""
            INSERT INTO im.user_state_event_outbox
                (user_id, source_event_id, projection_kind, payload, created_at, next_attempt_at, source_room_id)
            VALUES (\(bind: peer.userID), \(bind: sourceEventID), 'direct_read_receipt',
                \(bind: payloadData),
                \(bind: now), \(bind: now), \(bind: roomID))
            """).run()
        return try .init(peer.userID.uuidString)
    }

    /// 把读者自己的已读水位投影给该账号的全部设备。
    ///
    /// 这是用户级状态：内容不需要重新拉取，其他设备收到该水位即可清零对应房间的未读。
    /// 与对端可见性和已读回执偏好无关——读者始终有权知道自己的阅读进度。
    ///
    /// - Parameters:
    ///   - recipientID: 读者账号。
    ///   - roomID: 房间。
    ///   - sequence: 推进后的已读水位。
    ///   - recordedAt: 回执记录时刻。
    ///   - sourceEventID: 幂等来源事件，由调用方的操作标识提供。
    ///   - now: 服务端统一授时时刻。
    ///   - sql: 已持有房间行与回执行的数据库句柄。
    /// - Throws: 序号无法分配或持久化失败。
    private func appendOwnReadWatermarkProjection(
        recipientID: UUID,
        roomID: UUID,
        sequence: Int64,
        recordedAt: Date,
        sourceEventID: UUID,
        now: Date,
        sql: any SQLDatabase
    ) async throws {
        guard sequence > 0,
              postgresTimestampCanEncode(recordedAt),
              let recordedAtMs = Int64(exactly: (recordedAt.timeIntervalSince1970 * 1_000).rounded(.down))
        else {
            throw ReadReceiptStoreError.corruptPersistenceState
        }
        var watermark = IMPersonalOwnReadWatermarkPayload()
        watermark.roomID = roomID.wireBytes
        watermark.readThroughRoomSequence = UInt64(sequence)
        watermark.recordedAtMs = recordedAtMs
        var wire = IMPersonalSyncPayload()
        wire.ownReadWatermark = watermark
        let payloadData = try wire.serializedDeterministicData()
        try await sql.raw("""
            INSERT INTO im.user_state_event_outbox
                (user_id, source_event_id, projection_kind, payload, created_at, next_attempt_at, source_room_id)
            VALUES (\(bind: recipientID), \(bind: sourceEventID), 'own_read_watermark',
                \(bind: payloadData),
                \(bind: now), \(bind: now), \(bind: roomID))
            """).run()
    }

    private func appendPreferenceProjection(recipientID: UUID, sourceEventID: UUID, preferences: ReadReceiptPreferences, revision: Int64, now: Date, sql: any SQLDatabase) async throws -> UInt64 {
        guard revision > 0,
              let updatedAtMs = Int64(exactly: (preferences.updatedAt.timeIntervalSince1970 * 1_000).rounded(.towardZero)),
              let sequence = try await sql.raw("INSERT INTO im.user_sync_sequences (user_id, next_sequence) VALUES (\(bind: recipientID), 1) ON CONFLICT (user_id) DO UPDATE SET next_sequence = im.user_sync_sequences.next_sequence + 1 WHERE im.user_sync_sequences.next_sequence < \(bind: Int64.max) RETURNING next_sequence").first(decoding: ReceiptSyncSequenceRow.self),
              sequence.nextSequence > 0
        else { throw ReadReceiptStoreError.corruptPersistenceState }
        var item = IMPersonalReadReceiptPreferencesPayload()
        item.preferenceRevision = UInt64(revision)
        item.allowsDirectReadReceipts = preferences.allowsDirectReadReceipts
        item.allowsGroupReadReceipts = preferences.allowsGroupReadReceipts
        item.updatedAtMs = updatedAtMs
        var wire = IMPersonalSyncPayload()
        wire.readReceiptPreferences = item
        let payloadData = try wire.serializedDeterministicData()
        try await sql.raw("INSERT INTO im.user_sync_log (user_id, user_sync_sequence, source_event_id, projection_kind, payload, created_at) VALUES (\(bind: recipientID), \(bind: sequence.nextSequence), \(bind: sourceEventID), 'read_receipt_preferences', \(bind: payloadData), \(bind: now))").run()
        return UInt64(sequence.nextSequence)
    }

}

/// 回执微批次逐行检查激活有效性。不同于逐条路径的围栏，
/// 权限不匹配不能回滚其他有效记录。SQL 或加锁失败仍使整个事务抛错。
/// 在取得全部规范房间锁和租约锁，并读取一次数据库时钟之前，
/// 不执行重放读取或结果生成。
private func receiptActivationValidities(
    tokens: [RoomActivationToken], sql: any SQLDatabase,
    timeouts: RoomActivationSQLTimeouts
) async throws -> [UUID: Bool] {
    try await setRoomActivationSQLTimeouts(timeouts, sql: sql)
    let ordered = try tokens.map { token -> (UUID, RoomActivationToken) in
        guard let room = token.roomID.uuidValue else { throw ReadReceiptStoreError.invalidRequest }
        return (room, token)
    }.sorted { $0.0.uuidString < $1.0.uuidString }
    guard !ordered.isEmpty, Set(ordered.map { $0.0 }).count == ordered.count else {
        throw ReadReceiptStoreError.invalidRequest
    }
    var ownerMatched: [(UUID, RoomActivationToken)] = []
    for (room, token) in ordered {
        do {
            try await lockRoomActivationOwner(roomID: room, owner: token.owner, sql: sql, schema: "im")
            ownerMatched.append((room, token))
        } catch let error as RoomActorStateError {
            switch error {
            case .roomNotFound, .ownerChanged: break
            default: throw error
            }
        }
    }
    var validities = Dictionary(uniqueKeysWithValues: ordered.map { ($0.0, false) })
    for (room, _) in ownerMatched { validities[room] = true }
    return validities
}

private struct GroupReceiptOperationKey: Hashable {
    let userID: UUID
    let operationID: UUID
}

private struct GroupReceiptBatchInput: Sendable {
    var ownerIsValid = true
    let ordinal: Int32
    let roomID: UUID
    let userID: UUID
    let operationID: UUID
    let requestedSequence: Int64
    let recordedAt: Date

    init(ordinal: Int, request: ReadReceiptRecordRequest) throws {
        guard let ordinal = Int32(exactly: ordinal) else {
            throw ReadReceiptStoreError.invalidRequest
        }
        self.ordinal = ordinal
        roomID = try persistenceUUID(request.command.roomID, invalid: ReadReceiptStoreError.corruptPersistenceState)
        userID = try persistenceUUID(request.command.actorUserID, invalid: ReadReceiptStoreError.corruptPersistenceState)
        operationID = try persistenceUUID(request.command.operationID, invalid: ReadReceiptStoreError.corruptPersistenceState)
        requestedSequence = try persistenceSigned(
            request.command.readThroughRoomSequence
        , invalid: ReadReceiptStoreError.corruptPersistenceState)
        recordedAt = request.now
        guard postgresTimestampCanEncode(recordedAt) else {
            throw ReadReceiptStoreError.invalidRequest
        }
    }
}

private struct GroupReceiptBatchRow: Sendable {
    let ordinal: Int
    let status: String
    let resultingSequence: Int64?
    let recordedAt: Date?
    let watermarkOperationID: UUID?
    let watermarkSequence: Int64?
    let watermarkUpdatedAt: Date?
}

private struct GroupReceiptWatermarkOutboxEntry: Sendable {
    let userID: UUID
    let sourceEventID: UUID
    let payload: ByteBuffer
    let createdAt: Date
    let sourceRoomID: UUID
}

private struct GroupReceiptWatermarkOutboxStatement: PostgresPreparedStatement {
    static let name = "im_group_read_receipt_watermark_outbox_v1"
    static let sql = """
        WITH inserted AS (
            INSERT INTO im.user_state_event_outbox
                (user_id, source_event_id, projection_kind, payload, created_at, next_attempt_at, source_room_id)
            SELECT source.user_id, source.source_event_id, 'own_read_watermark',
                   source.payload, source.created_at, source.created_at, source.source_room_id
            FROM unnest(
                $1::uuid[], $2::uuid[], $3::bytea[], $4::timestamptz[], $5::uuid[]
            ) AS source(user_id, source_event_id, payload, created_at, source_room_id)
            RETURNING 1
        )
        SELECT count(*)::bigint FROM inserted
        """

    typealias Row = Int64
    let entries: [GroupReceiptWatermarkOutboxEntry]

    func makeBindings() throws -> PostgresBindings {
        var bindings = PostgresBindings(capacity: 5)
        bindings.append(entries.map(\.userID))
        bindings.append(entries.map(\.sourceEventID))
        bindings.append(entries.map(\.payload))
        bindings.append(entries.map(\.createdAt))
        bindings.append(entries.map(\.sourceRoomID))
        return bindings
    }

    func decodeRow(_ row: PostgresRow) throws -> Int64 {
        try row.decode(Int64.self)
    }
}

/// 操作锁必须在写入语句开始之前、于单独一条语句中取得。
///
/// PostgreSQL READ COMMITTED 会在语句开始时取得快照；
/// 若重试是在写入语句内部等待某个在途操作锁，
/// 那份快照就无法看到它刚刚等待到的提交。
private struct GroupReceiptBatchLockStatement: PostgresPreparedStatement {
    static let name = "im_group_read_receipt_batch_locks_v3"
    static let sql = """
        WITH RECURSIVE input AS MATERIALIZED (
            SELECT source.room_id, source.user_id, source.operation_id
            FROM unnest($1::uuid[], $2::uuid[], $3::uuid[]) AS source(
                room_id, user_id, operation_id
            )
        ), lock_key_set AS MATERIALIZED (
            SELECT DISTINCT candidate.lock_key
            FROM (
                SELECT hashtextextended(
                    'read-receipt-operation:' || input.user_id::text
                        || ':' || input.operation_id::text,
                    0
                ) AS lock_key
                FROM input
                UNION ALL
                SELECT hashtextextended(
                    'read-receipt-state:' || input.room_id::text
                        || ':' || input.user_id::text,
                    0
                ) AS lock_key
                FROM input
            ) AS candidate
        ), ordered AS MATERIALIZED (
            SELECT (row_number() OVER (ORDER BY lock_key) - 1)::integer
                       AS ordinal,
                   lock_key
            FROM lock_key_set
        ), acquired(ordinal, lock_acquired) AS (
            SELECT ordered.ordinal,
                   pg_advisory_xact_lock(ordered.lock_key)
            FROM ordered
            WHERE ordered.ordinal = 0

            UNION ALL

            SELECT ordered.ordinal,
                   pg_advisory_xact_lock(ordered.lock_key)
            FROM acquired AS previous
            JOIN ordered ON ordered.ordinal = previous.ordinal + 1
        )
        SELECT count(*)::bigint FROM acquired
        """

    typealias Row = Int64
    let inputs: [GroupReceiptBatchInput]

    func makeBindings() throws -> PostgresBindings {
        var bindings = PostgresBindings(capacity: 3)
        bindings.append(inputs.map(\.roomID))
        bindings.append(inputs.map(\.userID))
        bindings.append(inputs.map(\.operationID))
        return bindings
    }

    func decodeRow(_ row: PostgresRow) throws -> Int64 {
        try row.decode(Int64.self)
    }
}

private struct GroupReceiptBatchRoomLockStatement: PostgresPreparedStatement {
    static let name = "im_group_read_receipt_room_locks"
    static let sql = "SELECT room_id FROM im.rooms WHERE room_id = ANY($1::uuid[]) ORDER BY room_id FOR SHARE"
    typealias Row = UUID
    let roomIDs: [UUID]
    func makeBindings() throws -> PostgresBindings {
        var bindings = PostgresBindings(capacity: 1)
        bindings.append(roomIDs)
        return bindings
    }
    func decodeRow(_ row: PostgresRow) throws -> UUID {
        try row.decode(UUID.self)
    }
}

private struct GroupReceiptBatchStatement: PostgresPreparedStatement {
    static let name = "im_group_read_receipt_batch_record_v8"
    static let sql = """
        WITH input AS MATERIALIZED (
            SELECT source.ordinal, source.room_id, source.user_id,
                   source.operation_id, source.requested_sequence, source.owner_is_valid,
                   source.recorded_at
            FROM unnest(
                $1::integer[], $2::uuid[], $3::uuid[], $4::uuid[],
                $5::bigint[], $6::timestamptz[], $7::boolean[]
            ) AS source(
                ordinal, room_id, user_id, operation_id,
                requested_sequence, recorded_at, owner_is_valid
            )
        ), prior AS MATERIALIZED (
            SELECT input.ordinal, operation.room_id, prior_room.room_kind AS prior_room_kind,
                   operation.requested_room_sequence,
                   operation.resulting_room_sequence,
                   operation.recorded_at
            FROM input
            JOIN im.read_receipt_operations AS operation
              ON operation.user_id = input.user_id
             AND operation.operation_id = input.operation_id
            JOIN im.rooms AS prior_room
              ON prior_room.room_id = operation.room_id
            WHERE input.owner_is_valid
        ), room_context AS MATERIALIZED (
            SELECT input.ordinal, room.room_kind, room.room_sequence,
                   CASE WHEN room.room_id IS NULL THEN NULL
                        ELSE EXISTS (
                            SELECT 1
                            FROM im.room_memberships AS membership
                            WHERE membership.room_id = room.room_id
                              AND membership.user_id = input.user_id
                              AND membership.joined_revision
                                    <= room.membership_revision
                              AND (
                                  membership.left_revision IS NULL
                                  OR membership.left_revision
                                        > room.membership_revision
                              )
                        )
                   END AS actor_is_member
            FROM input
            LEFT JOIN im.rooms AS room
              ON room.room_id = input.room_id
        ), eligible AS MATERIALIZED (
            SELECT input.*
            FROM input
            JOIN room_context AS context USING (ordinal)
            WHERE NOT EXISTS (
                    SELECT 1 FROM prior WHERE prior.ordinal = input.ordinal
                  )
              AND input.owner_is_valid
              AND context.room_kind = 'group'
              AND context.room_sequence >= input.requested_sequence
              AND context.actor_is_member
        ), desired AS MATERIALIZED (
            SELECT room_id, user_id,
                   max(requested_sequence) AS requested_sequence,
                   max(recorded_at) AS recorded_at
            FROM eligible
            GROUP BY room_id, user_id
        ), prior_watermarks AS MATERIALIZED (
            SELECT desired.room_id, desired.user_id,
                   COALESCE(receipt.read_through_room_sequence, 0) AS sequence
            FROM desired
            LEFT JOIN im.room_read_receipts AS receipt USING (room_id, user_id)
        ), advanced AS (
            INSERT INTO im.room_read_receipts
                (room_id, user_id, read_through_room_sequence, updated_at)
            SELECT room_id, user_id, requested_sequence, recorded_at
            FROM desired
            JOIN prior_watermarks USING (room_id, user_id)
            ORDER BY room_id, user_id
            ON CONFLICT (room_id, user_id) DO UPDATE
            SET read_through_room_sequence = GREATEST(
                    im.room_read_receipts.read_through_room_sequence,
                    EXCLUDED.read_through_room_sequence
                ),
                updated_at = CASE
                    WHEN EXCLUDED.read_through_room_sequence
                        > im.room_read_receipts.read_through_room_sequence
                    THEN EXCLUDED.updated_at
                    ELSE im.room_read_receipts.updated_at
                END
            RETURNING room_id, user_id, read_through_room_sequence, updated_at
        ), recorded AS (
            INSERT INTO im.read_receipt_operations
                (user_id, operation_id, room_id,
                 requested_room_sequence, resulting_room_sequence,
                 recorded_at, projection_recipient_user_id)
            SELECT eligible.user_id, eligible.operation_id, eligible.room_id,
                   eligible.requested_sequence,
                   advanced.read_through_room_sequence,
                   eligible.recorded_at, NULL
            FROM eligible
            JOIN advanced USING (room_id, user_id)
            ORDER BY eligible.user_id, eligible.operation_id
            RETURNING user_id, operation_id, resulting_room_sequence,
                      recorded_at
        ), watermark_targets AS MATERIALIZED (
            SELECT chosen.ordinal AS chosen_ordinal,
                   chosen.operation_id AS watermark_operation_id,
                   advanced.read_through_room_sequence AS watermark_sequence,
                   advanced.updated_at AS watermark_updated_at
            FROM advanced
            JOIN prior_watermarks USING (room_id, user_id)
            JOIN LATERAL (
                SELECT eligible.ordinal, eligible.operation_id
                FROM eligible
                JOIN recorded USING (user_id, operation_id)
                WHERE eligible.room_id = advanced.room_id AND eligible.user_id = advanced.user_id
                ORDER BY eligible.requested_sequence DESC, eligible.ordinal
                LIMIT 1
            ) AS chosen ON TRUE
            WHERE advanced.read_through_room_sequence > prior_watermarks.sequence
        )
        SELECT input.ordinal,
               CASE
                   WHEN NOT input.owner_is_valid THEN 'owner_changed'
                   WHEN prior.prior_room_kind = 'direct' AND prior.room_id = input.room_id
                   THEN 'not_group'
                   WHEN context.room_kind='group' AND context.room_sequence < input.requested_sequence
                   THEN 'room_sequence_not_found'
                   WHEN context.room_kind='group' AND NOT context.actor_is_member
                   THEN 'actor_not_member'
                   WHEN prior.ordinal IS NOT NULL
                        AND prior.room_id = input.room_id
                        AND prior.requested_room_sequence
                              = input.requested_sequence
                   THEN 'idempotent'
                   WHEN prior.ordinal IS NOT NULL
                   THEN 'idempotency_conflict'
                   WHEN context.room_kind IS NULL
                   THEN 'room_not_found'
                   WHEN context.room_kind <> 'group'
                   THEN 'not_group'
                   WHEN context.room_sequence < input.requested_sequence
                   THEN 'room_sequence_not_found'
                   WHEN NOT context.actor_is_member
                   THEN 'actor_not_member'
                   WHEN recorded.operation_id IS NOT NULL
                   THEN 'recorded'
                   ELSE 'corrupt'
               END AS status,
               COALESCE(
                   prior.resulting_room_sequence,
                   recorded.resulting_room_sequence
               ) AS resulting_room_sequence,
               COALESCE(prior.recorded_at, recorded.recorded_at)
                   AS recorded_at,
               watermark_targets.watermark_operation_id,
               watermark_targets.watermark_sequence,
               watermark_targets.watermark_updated_at
        FROM input
        JOIN room_context AS context USING (ordinal)
        LEFT JOIN prior USING (ordinal)
        LEFT JOIN recorded
          ON recorded.user_id = input.user_id
         AND recorded.operation_id = input.operation_id
        LEFT JOIN watermark_targets
          ON watermark_targets.chosen_ordinal = input.ordinal
        ORDER BY input.ordinal
        """

    typealias Row = GroupReceiptBatchRow
    let inputs: [GroupReceiptBatchInput]

    init(inputs: [GroupReceiptBatchInput]) throws {
        guard !inputs.isEmpty,
              inputs.enumerated().allSatisfy({
                  Int($0.element.ordinal) == $0.offset
              })
        else { throw ReadReceiptStoreError.invalidRequest }
        self.inputs = inputs
    }

    func makeBindings() throws -> PostgresBindings {
        var bindings = PostgresBindings(capacity: 7)
        bindings.append(inputs.map(\.ordinal))
        bindings.append(inputs.map(\.roomID))
        bindings.append(inputs.map(\.userID))
        bindings.append(inputs.map(\.operationID))
        bindings.append(inputs.map(\.requestedSequence))
        // 使用逐条路径的二进制 Date 编码。
        // 浮点 Unix 秒配合 to_timestamp 可能对同一时刻产生不同舍入。
        bindings.append(inputs.map(\.recordedAt))
        bindings.append(inputs.map(\.ownerIsValid))
        return bindings
    }

    func decodeRow(_ row: PostgresRow) throws -> GroupReceiptBatchRow {
        let decoded = try row.decode(
            (Int32, String, Int64?, Date?, UUID?, Int64?, Date?).self
        )
        return .init(
            ordinal: Int(decoded.0),
            status: decoded.1,
            resultingSequence: decoded.2,
            recordedAt: decoded.3,
            watermarkOperationID: decoded.4,
            watermarkSequence: decoded.5,
            watermarkUpdatedAt: decoded.6
        )
    }
}

private struct ReceiptRoomRow: Decodable {
    let roomSequence: Int64
    let membershipRevision: Int64
    let recordedAt: Date
    enum CodingKeys: String, CodingKey {
        case roomSequence = "room_sequence"
        case membershipRevision = "membership_revision"
        case recordedAt = "recorded_at"
    }
}
private struct ReceiptExistsRow: Decodable { let exists: Int }
private struct ReceiptStateRow: Decodable { let sequence: Int64; enum CodingKeys: String, CodingKey { case sequence = "read_through_room_sequence" } }
private struct ReceiptOperationReplayRow: Decodable {
    let roomID: UUID
    let requestedSequence: Int64
    let resultingSequence: Int64
    let recordedAt: Date
    enum CodingKeys: String, CodingKey {
        case roomID = "room_id", requestedSequence = "requested_room_sequence"
        case resultingSequence = "resulting_room_sequence", recordedAt = "recorded_at"
    }
}
private struct ReceiptPeerRow: Decodable { let userID: UUID; enum CodingKeys: String, CodingKey { case userID = "user_id" } }
private struct ReceiptPreferenceStateRow: Decodable { let allowsDirect: Bool; enum CodingKeys: String, CodingKey { case allowsDirect = "allows_direct_read_receipts" } }
private struct ReceiptPreferenceRevisionRow: Decodable { let revision: Int64 }
private struct ReceiptSyncSequenceRow: Decodable { let nextSequence: Int64; enum CodingKeys: String, CodingKey { case nextSequence = "next_sequence" } }
private struct ReceiptReaderContextRow: Decodable {
    let messageRoomSequence: Int64
    let committedMembershipRevision: Int64
    let currentMembershipRevision: Int64
    enum CodingKeys: String, CodingKey {
        case messageRoomSequence = "room_sequence"
        case committedMembershipRevision = "committed_membership_revision"
        case currentMembershipRevision = "current_membership_revision"
    }
}
private struct ReceiptReaderRow: Decodable {
    let userID: UUID
    let readThroughRoomSequence: Int64
    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case readThroughRoomSequence = "read_through_room_sequence"
    }
}
private struct ReceiptReaderCandidateRow: Decodable {
    let userID: UUID
    let readThroughRoomSequence: Int64
    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case readThroughRoomSequence = "read_through_room_sequence"
    }
}
private struct ReceiptVisibleIdentityRow: Decodable {
    let userID: UUID
    let publicHandle: String
    let displayName: String
    let accountKind: String
    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case publicHandle = "public_handle"
        case displayName = "display_name"
        case accountKind = "account_kind"
    }
}
private struct ReceiptCursor: Codable {
    let version: Int
    let roomID: UUID
    let messageID: UUID
    let actorUserID: UUID
    let messageRoomSequence: Int64
    let committedMembershipRevision: Int64
    let readThroughRoomSequence: Int64
    let userID: UUID
}

/// 生成回执墓碑的来源事件 ID。
///
/// 采用 UUIDv5 形态、由 SHA-256 派生的 ID，使同一次偏好操作在重试之间保持稳定，
/// 同时让每个单聊房间拥有自己的投影标识。
/// 数据库的非扇出唯一性围栏因此可以保持严格。
///
/// - Parameters:
///   - operationID: 偏好操作标识。
///   - roomID: 目标房间标识。
/// - Returns: 稳定派生的来源事件 ID。
func receiptTombstoneSourceEventID(operationID: UUID, roomID: UUID) -> UUID {
    let input = "im:read-receipt-tombstone:\(operationID.uuidString.lowercased()):\(roomID.uuidString.lowercased())"
    var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    return UUID(uuid: (
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11],
        bytes[12], bytes[13], bytes[14], bytes[15]
    ))
}
private func receiptCursor(_ value: String) throws -> ReceiptCursor { guard let data = Data(base64Encoded: value), let result = try? ServerJSON.decode(ReceiptCursor.self, from: data) else { throw ReadReceiptStoreError.invalidRequest }; return result }
private func receiptCursorString(
    roomID: UUID,
    messageID: UUID,
    actorUserID: UUID,
    context: ReceiptReaderContextRow,
    readThroughRoomSequence: Int64,
    userID: UUID
) throws -> String {
    let encoded = try ServerJSON.encode(ReceiptCursor(
        version: 3,
        roomID: roomID,
        messageID: messageID,
        actorUserID: actorUserID,
        messageRoomSequence: context.messageRoomSequence,
        committedMembershipRevision: context.committedMembershipRevision,
        readThroughRoomSequence: readThroughRoomSequence,
        userID: userID
    ))
    return encoded.base64EncodedString()
}

private func receiptUnsigned(_ value: Int64) throws -> UInt64 { guard value > 0 else { throw ReadReceiptStoreError.corruptPersistenceState }; return UInt64(value) }
