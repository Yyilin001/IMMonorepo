@testable import IMServerApplication
@testable import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit
import Testing
@testable import IMServer
@testable import IMServerGateway
@testable import IMServerInfrastructure

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("sliding device session renewal extends session and offline revocation capability across original initial window")
    func deviceSessionSlidingRenewalAdvancesExpiryAndRevocationCapability() async throws {
        try await withRoomWriteSchema(maxConnectionsPerEventLoop: 2) { resources, sql in
            let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            let key = try AccessTokenHMACKey(rawBytes: Data(repeating: 0x71, count: 32))
            let replayKey = try CredentialReplayEnvelopeKey(rawBytes: Data(repeating: 0x72, count: 32))
            func issuer(at time: Date) throws -> PostgresDeviceCredentialService {
                try .init(
                    database: resources.database(.psql),
                    tokenHMACKey: key,
                    replayEnvelopeKey: replayKey,
                    accessTokenLifetime: 300,
                    refreshCredentialLifetime: 1_000,
                    sessionIdleLifetime: 1_000,
                    maximumSessionLifetime: nil,
                    registrationPolicy: .init(maximumActiveDevices: 4, maximumNewDevicesPerWindow: 10, window: 3_600),
                    now: { time }
                )
            }

            let user = try UserID(UUID().uuidString)
            let slidingDevice = try DeviceID(UUID().uuidString)
            let idleDevice = try DeviceID(UUID().uuidString)

            guard case .issued(let initial) = try await issuer(at: start).register(
                .init(userID: user, deviceID: slidingDevice, operationID: UUID())
            ) else {
                throw DeviceCredentialServiceError.unavailable
            }
            guard case .issued(let idleInitial) = try await issuer(at: start).register(
                .init(userID: user, deviceID: idleDevice, operationID: UUID())
            ) else {
                throw DeviceCredentialServiceError.unavailable
            }
            #expect(initial.revocationCredentialExpiresAt == start.addingTimeInterval(1_600))

            // 第一次在 t+600 刷新，会话窗口滑动至 t+1600。
            let t1 = start.addingTimeInterval(600)
            let refresh1 = try DeviceCredentialRefresh(
                userID: user,
                deviceID: slidingDevice,
                refreshCredential: initial.refreshCredential,
                revocationCredential: initial.revocationCredential,
                operationID: UUID()
            )
            guard case .rotated(let rotated1) = try await issuer(at: t1).refresh(refresh1) else {
                throw DeviceCredentialServiceError.unavailable
            }
            #expect(rotated1.revocationCredential == initial.revocationCredential)
            #expect(rotated1.revocationCredentialExpiresAt == t1.addingTimeInterval(1_600))

            // 第二次在 t+1200（已超过初始 1000s 生命周期）刷新，会话窗口继续滑动至 t+2200。
            let t2 = start.addingTimeInterval(1_200)
            let refresh2 = try DeviceCredentialRefresh(
                userID: user,
                deviceID: slidingDevice,
                refreshCredential: rotated1.refreshCredential,
                revocationCredential: rotated1.revocationCredential,
                operationID: UUID()
            )
            guard case .rotated(let rotated2) = try await issuer(at: t2).refresh(refresh2) else {
                throw DeviceCredentialServiceError.unavailable
            }
            #expect(rotated2.revocationCredential == initial.revocationCredential)
            #expect(rotated2.revocationCredentialExpiresAt == t2.addingTimeInterval(1_600))
            #expect(try await issuer(at: t2).refresh(refresh2) == .idempotent(rotated2))

            // 未刷新的闲置设备在 t+1000 到期后终局拒绝续期。
            let idleExpired = try await issuer(at: t2).refresh(
                .init(
                    userID: user,
                    deviceID: idleDevice,
                    refreshCredential: idleInitial.refreshCredential,
                    revocationCredential: idleInitial.revocationCredential,
                    operationID: UUID()
                )
            )
            #expect(idleExpired == .terminalRejection)

            let slidingUUID = try #require(slidingDevice.uuidValue)
            let persistedAfterRefresh = try #require(try await sql.raw("""
                SELECT (last_active_at = \(bind: t2) AND session_expires_at = \(bind: t2.addingTimeInterval(1_000))) AS exists
                FROM im.auth_devices WHERE device_id = \(bind: slidingUUID)
                """).first(decoding: ExistsRow.self))
            #expect(persistedAfterRefresh.exists)

            // 在 t+1400 验证网关认证通过，再在 t+1700（已超过初始撤销能力过期时间 t+1600）验证离线自撤销能力仍可兑现。
            let authTime = start.addingTimeInterval(1_400)
            let authenticator = PostgresGatewayAuthenticator(
                database: resources.database(.psql),
                tokenKey: key,
                now: { authTime }
            )
            let authenticated = try await authenticator.authenticateSession(
                accessToken: rotated2.accessToken,
                deviceID: slidingDevice
            )
            // The delayed activity writer retains this fixture's PostgreSQL pool.
            // Drain it before the schema and its EventLoop are torn down.
            await authenticator.flushActivityForTesting()
            #expect(authenticated.userID == user)

            let redeemTime = start.addingTimeInterval(1_700)
            let sessions = PostgresDeviceSessionService(database: resources.database(.psql), now: { redeemTime })
            #expect(try await sessions.sessions(for: user, cursor: nil, pageSize: 10).sessions.map(\.deviceID) == [slidingDevice])
            let redeemed = try await sessions.redeem(
                rotated2.revocationCredential,
                operationID: UUID()
            )
            #expect(redeemed == .applied)
        }
    }

    @Test("send completions archive into monthly range partitions after dispatch and preserve historical message acceptance facts")
    func sendCompletionSubmissionWindowAndPartitionedArchival() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let nowMs = UInt64(now.timeIntervalSince1970 * 1_000)
            let deadlineMs = nowMs + 60_000
            let profile = try forwardImportTestProfile()
            let writeStore = PostgresRoomWriteStore(
                database: database,
                strangerMessagePolicy: try .init(maximumMessagesPerWindow: 100, window: 86_400),
                contentReviewMode: .disabled
            ).usingControlDatabase(database)
            let store = fixtureMessageSendOperationStore(
                database: database,
                writes: writeStore,
                clock: { now }
            )

            let command = try MessageSendOperationCommand(
                command: .init(
                    roomID: roomID,
                    senderUserID: senderID,
                    clientMessageID: .init(uuid: UUID()),
                    text: "group message before archive",
                    limits: .init(maxUTF8Bytes: 128)
                ),
                firstSubmissionDeadlineMilliseconds: deadlineMs
            )

            let (acceptedMessageID, acceptedEventID, acceptedRoomSequence): (MessageID, EventID, Int64) = try await withRoomActivation(
                database: database,
                roomID: roomID
            ) { token in
                let generatedMessageID = MessageID(uuid: UUID())
                let generatedEventID = EventID(uuid: UUID())
                guard case .receipt(let receipt) = try await store.send(
                    command,
                    token: token,
                    capacityProfile: profile,
                    identifiers: .init(messageID: generatedMessageID, eventID: generatedEventID)
                ),
                case .accepted(let outcome) = receipt.outcome else {
                    throw MessageOperationValidationError.invalidReceipt
                }
                return (outcome.messageID, generatedEventID, Int64(outcome.roomSequence))
            }

            // 群聊 room_event 消息同样在 im.messages 持久化了接受事件事实，后续编辑/订阅不再依赖热回执表。
            let storedAcceptance = try #require(try await sql.raw("""
                SELECT (accepted_event_storage = 'room_event'
                    AND accepted_event_id = \(bind: acceptedEventID.uuidValue!)
                    AND accepted_membership_revision IS NOT NULL) AS exists
                FROM im.messages WHERE message_id = \(bind: acceptedMessageID.uuidValue!)
                """).first(decoding: ExistsRow.self))
            #expect(storedAcceptance.exists)

            // 未开启归档栅栏时直接 DELETE 仍被防篡改触发器拦截。
            await #expect(throws: (any Error).self) {
                try await sql.raw("DELETE FROM im.message_send_completions WHERE room_id = \(bind: roomUUID)").run()
            }

            // CDC 尚未投递（room_dispatch_progress 未推进到 room_sequence）时，即使超过 16 天也绝不归档删除。
            let after16Days = now.addingTimeInterval(16 * 86_400)
            let housekeeping = PostgresControlPlaneHousekeepingStore(database: database)
            let unDeliveredBatch = try await housekeeping.purgeTerminal(
                now: after16Days,
                retention: 86_400,
                idempotencyRetention: IdempotencyPolicy.minimumServerRetention,
                limit: 64
            )
            #expect(unDeliveredBatch.archivedSendCompletionRows == 0)
            #expect(try await count("im.message_send_completions", on: sql) == 1)

            // 推进 room_dispatch_progress 后，满 15 天活跃期的热表记录在第 16 天即自动迁入按月范围分区冷表，释放热表 B-Tree。
            try await sql.raw("""
                INSERT INTO im.room_dispatch_progress (
                    room_id, delivered_through, delivered_event_id, pending_through, pending_event_id
                ) VALUES (
                    \(bind: roomUUID), \(bind: acceptedRoomSequence), \(bind: acceptedEventID.uuidValue!),
                    \(bind: acceptedRoomSequence), \(bind: acceptedEventID.uuidValue!)
                )
                ON CONFLICT (room_id) DO UPDATE
                SET delivered_through = EXCLUDED.delivered_through,
                    delivered_event_id = EXCLUDED.delivered_event_id,
                    pending_through = GREATEST(im.room_dispatch_progress.pending_through, EXCLUDED.pending_through),
                    pending_event_id = EXCLUDED.pending_event_id
                """).run()

            let archivedBatch = try await housekeeping.purgeTerminal(
                now: after16Days,
                retention: 86_400,
                idempotencyRetention: IdempotencyPolicy.minimumServerRetention,
                limit: 64
            )
            #expect(archivedBatch.archivedSendCompletionRows == 1)
            #expect(archivedBatch.droppedSendCompletionArchivePartitions == 0)
            #expect(try await count("im.message_send_completions", on: sql) == 0)
            #expect(try await count("im.message_send_completions_archive", on: sql) == 1)

            // 热回执归档删除后，历史消息的接受事实查询以及编辑、撤回仍然完全正常。
            let factAfterArchive = try await messageAcceptanceFact(
                messageID: acceptedMessageID.uuidValue!,
                roomID: roomUUID,
                sql: sql
            )
            #expect(factAfterArchive.eventID == acceptedEventID.uuidValue!)
            #expect(factAfterArchive.roomSequence == acceptedRoomSequence)

            let mutationStore = PostgresMessageMutationOperationStore(
                database: database,
                contentReviewMode: .disabled,
                clock: { after16Days }
            )
            let after16DaysMs = UInt64(after16Days.timeIntervalSince1970 * 1_000)
            let editCommand = try MessageEditOperationCommand(
                command: .init(
                    roomID: roomID,
                    actorUserID: senderID,
                    operationID: .init(uuid: UUID()),
                    messageID: acceptedMessageID,
                    expectedMessageRevision: 1,
                    text: "edited after hot send completion archived",
                    maximumUTF8Bytes: 128
                ),
                firstSubmissionDeadlineMilliseconds: after16DaysMs + 60_000
            )
            let editRoomSeq: Int64 = try await withRoomActivation(database: database, roomID: roomID) { token in
                guard case .receipt(let receipt) = try await mutationStore.edit(
                    editCommand,
                    token: token,
                    capacityProfile: profile,
                    eventID: .init(uuid: UUID()),
                    now: after16Days,
                    maximumUTF8Bytes: 128
                ),
                case .committed(let commit) = receipt.outcome else {
                    throw MessageOperationValidationError.invalidReceipt
                }
                return Int64(commit.roomSequence)
            }
            #expect(try await count("im.message_edit_visibility", on: sql) == 1)
            #expect(try await count("im.message_mutation_receipts", on: sql) == 1)

            // 活跃未撤回消息的 message_edit_visibility 即使运行维护也绝不会被误删。
            let editEventID = UUID()
            try await sql.raw("""
                UPDATE im.room_dispatch_progress
                SET delivered_through = \(bind: editRoomSeq),
                    delivered_event_id = \(bind: editEventID),
                    pending_through = \(bind: editRoomSeq),
                    pending_event_id = \(bind: editEventID)
                WHERE room_id = \(bind: roomUUID)
                """).run()
            let activeVisibilityCheck = try await housekeeping.purgeTerminal(
                now: after16Days.addingTimeInterval(10 * 86_400),
                retention: 86_400,
                idempotencyRetention: IdempotencyPolicy.minimumServerRetention,
                limit: 64
            )
            #expect(activeVisibilityCheck.purgedObsoleteEditVisibilityRows == 0)
            #expect(try await count("im.message_edit_visibility", on: sql) == 1)

            // 携带提交截止时间的延迟恢复请求在冷分区保留期内仍可命中原始成功回执，且不会回写污染热表。
            let lateStore = fixtureMessageSendOperationStore(
                database: database,
                writes: writeStore,
                clock: { after16Days }
            )
            let recoveryWithDeadline = try MessageSendOperationRecoveryRequest(
                identity: command.identity,
                fingerprint: command.fingerprint,
                domainFingerprint: command.command.fingerprint,
                action: .closeIfAbsent,
                firstSubmissionDeadlineMilliseconds: deadlineMs
            )
            try await withRoomActivation(database: database, roomID: roomID) { token in
                guard case .receipt(let archivedReceipt) = try await lateStore.recover(recoveryWithDeadline, token: token),
                      case .accepted(let archivedOutcome) = archivedReceipt.outcome else {
                    Issue.record("expected late recovery to resolve accepted receipt from archive partition")
                    return
                }
                #expect(archivedOutcome.messageID == acceptedMessageID)
                #expect(try await count("im.message_send_completions", on: sql) == 0)
            }

            // 撤回该消息并推进时间跨过整月幂等保留期（+75 天）：维护任务自动整月 DROP 归档分区，
            // 并一并回收已撤回消息的 message_edit_visibility 及过期的 message_mutation_receipts。
            let withdrawCommand = try MessageWithdrawalOperationCommand(
                command: .init(
                    roomID: roomID,
                    actorUserID: senderID,
                    operationID: .init(uuid: UUID()),
                    messageID: acceptedMessageID,
                    expectedMessageRevision: 2
                ),
                firstSubmissionDeadlineMilliseconds: after16DaysMs + 60_000
            )
            try await withRoomActivation(database: database, roomID: roomID) { token in
                guard case .receipt(let receipt) = try await mutationStore.withdraw(
                    withdrawCommand,
                    token: token,
                    capacityProfile: profile,
                    eventID: .init(uuid: UUID()),
                    now: after16Days
                ),
                case .committed = receipt.outcome else {
                    throw MessageOperationValidationError.invalidReceipt
                }
            }

            let after75Days = now.addingTimeInterval(75 * 86_400)
            let reclaimBatch = try await housekeeping.purgeTerminal(
                now: after75Days,
                retention: 86_400,
                idempotencyRetention: IdempotencyPolicy.minimumServerRetention,
                limit: 128
            )
            #expect(reclaimBatch.droppedSendCompletionArchivePartitions == 1)
            #expect(reclaimBatch.purgedObsoleteEditVisibilityRows == 1)
            #expect(try await count("im.message_send_completions_archive", on: sql) == 0)
            #expect(try await count("im.message_edit_visibility", on: sql) == 0)
            #expect(try await count("im.message_mutation_receipts", on: sql) == 0)

            let remainingPartitions = try await count("""
                pg_inherits
                JOIN pg_class parent ON parent.oid = pg_inherits.inhparent
                JOIN pg_namespace ns ON ns.oid = parent.relnamespace
                WHERE ns.nspname = 'im' AND parent.relname = 'message_send_completions_archive'
                """, on: sql)
            #expect(remainingPartitions == 0)

            // 归档月分区自动 DROP 后，超窗的发送/恢复与编辑/撤回均直接按时间戳返回 expiredUnsubmitted，零热表写入。
            let postDropSendStore = fixtureMessageSendOperationStore(
                database: database,
                writes: writeStore,
                clock: { after75Days }
            )
            let postDropMutationStore = PostgresMessageMutationOperationStore(
                database: database,
                contentReviewMode: .disabled,
                clock: { after75Days }
            )
            try await withRoomActivation(database: database, roomID: roomID) { token in
                guard case .receipt(let postDropReceipt) = try await postDropSendStore.recover(recoveryWithDeadline, token: token) else {
                    Issue.record("expected expired post-archive recovery to return terminal receipt")
                    return
                }
                #expect(postDropReceipt.outcome == .rejected(.expiredUnsubmitted))

                let neverSentExpired = try MessageSendOperationCommand(
                    command: .init(
                        roomID: roomID,
                        senderUserID: senderID,
                        clientMessageID: .init(uuid: UUID()),
                        text: "arrived after 14d window",
                        limits: .init(maxUTF8Bytes: 128)
                    ),
                    firstSubmissionDeadlineMilliseconds: deadlineMs
                )
                guard case .receipt(let expiredSendReceipt) = try await postDropSendStore.send(
                    neverSentExpired,
                    token: token,
                    capacityProfile: profile,
                    identifiers: .init(messageID: .init(uuid: UUID()), eventID: .init(uuid: UUID()))
                ) else {
                    Issue.record("expected late submission outside 14d recovery window to return expiredUnsubmitted")
                    return
                }
                #expect(expiredSendReceipt.outcome == .rejected(.expiredUnsubmitted))

                let lateEdit = try MessageEditOperationCommand(
                    command: .init(
                        roomID: roomID,
                        actorUserID: senderID,
                        operationID: .init(uuid: UUID()),
                        messageID: acceptedMessageID,
                        expectedMessageRevision: 2,
                        text: "stale edit after 75 days",
                        maximumUTF8Bytes: 128
                    ),
                    firstSubmissionDeadlineMilliseconds: after16DaysMs + 60_000
                )
                guard case .receipt(let expiredEditReceipt) = try await postDropMutationStore.edit(
                    lateEdit,
                    token: token,
                    capacityProfile: profile,
                    eventID: .init(uuid: UUID()),
                    now: after75Days,
                    maximumUTF8Bytes: 128
                ) else {
                    Issue.record("expected late edit outside 14d recovery window to return expiredUnsubmitted")
                    return
                }
                #expect(expiredEditReceipt.outcome == .rejected(.expiredUnsubmitted))

                let lateMutationRecover = try MessageMutationRecoveryRequest(
                    identity: lateEdit.identity,
                    fingerprint: lateEdit.fingerprint,
                    action: .closeIfAbsent,
                    firstSubmissionDeadlineMilliseconds: lateEdit.firstSubmissionDeadlineMilliseconds
                )
                guard case .receipt(let expiredMutRecoverReceipt) = try await postDropMutationStore.recover(
                    lateMutationRecover,
                    token: token,
                    now: after75Days
                ) else {
                    Issue.record("expected late mutation close outside 14d recovery window to return expiredUnsubmitted")
                    return
                }
                #expect(expiredMutRecoverReceipt.outcome == .rejected(.expiredUnsubmitted))

                #expect(try await count("im.message_send_completions", on: sql) == 0)
                #expect(try await count("im.message_mutation_receipts", on: sql) == 0)
            }
        }
    }

    @Test("控制面与转发不可变账本在 35 天幂等窗后通过栅栏回收，且源端回执落库自动完结未认领投递任务")
    func fencedControlAndForwardReceiptsReclaimAfterIdempotencyWindow() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_760_000_000)
            let expiredAt = now.addingTimeInterval(-36 * 86_400)
            let freshAt = now.addingTimeInterval(-2 * 86_400)
            let targetRoomUUID = UUID()
            try await sql.raw("""
                INSERT INTO im.rooms (room_id, room_kind, room_shard_id, capacity_profile_id, created_at)
                VALUES (\(bind: targetRoomUUID), 'group', 'room-a', 'group-standard', \(bind: expiredAt))
                """).run()

            // 1) 种入过期与新鲜的控制面不可变回执与群创建终态页。
            let expiredOp = UUID(), freshOp = UUID()
            try await sql.raw("""
                INSERT INTO im.room_operation_receipts (domain, actor_user_id, operation_id, room_id, kind, receipt, created_at)
                VALUES ('membership', \(bind: senderUUID), \(bind: expiredOp), \(bind: roomUUID), '', '{"ok":true}'::jsonb, \(bind: expiredAt)),
                       ('membership', \(bind: senderUUID), \(bind: freshOp), \(bind: roomUUID), '', '{"ok":true}'::jsonb, \(bind: freshAt))
                """).run()
            try await sql.raw("""
                INSERT INTO im.account_operation_receipts (domain, actor_user_id, operation_id, kind, receipt, created_at)
                VALUES ('social', \(bind: senderUUID), \(bind: expiredOp), 'relationship', '{"ok":true}'::jsonb, \(bind: expiredAt)),
                       ('social', \(bind: senderUUID), \(bind: freshOp), 'relationship', '{"ok":true}'::jsonb, \(bind: freshAt))
                """).run()
            try await sql.raw("""
                INSERT INTO im.direct_room_operation_handoffs (actor_user_id, operation_id, fingerprint, phase, receipt, updated_at)
                VALUES (\(bind: senderUUID), \(bind: expiredOp), '{"v":1}'::jsonb, 'resolved', '{"ok":true}'::jsonb, \(bind: expiredAt)),
                       (\(bind: senderUUID), \(bind: freshOp), '{"v":1}'::jsonb, 'resolved', '{"ok":true}'::jsonb, \(bind: freshAt))
                """).run()
            try await sql.raw("""
                INSERT INTO im.forward_plan_operations (next_action_at, actor_user_id, operation_id, command_json, progress_json, resolved_json, created_at)
                VALUES (\(bind: expiredAt), \(bind: senderUUID), \(bind: expiredOp), '{"c":1}'::jsonb, '{"p":1}'::jsonb, '{"r":1}'::jsonb, \(bind: expiredAt)),
                       (\(bind: freshAt), \(bind: senderUUID), \(bind: freshOp), '{"c":1}'::jsonb, '{"p":1}'::jsonb, '{"r":1}'::jsonb, \(bind: freshAt))
                """).run()

            let createdGroupRoom = UUID(), createdGroupEvent = UUID()
            try await sql.raw("""
                INSERT INTO im.group_creation_operations
                    (actor_user_id, operation_id, intent, room_id, event_id, room_shard_id, phase, accepted_member_count, copied_member_count, receipt, created_at, updated_at)
                VALUES (\(bind: senderUUID), \(bind: expiredOp), '{"title":"g"}'::jsonb, \(bind: createdGroupRoom), \(bind: createdGroupEvent), 'room-a', 'committed', 1, 1, '{"ok":true}'::jsonb, \(bind: expiredAt), \(bind: expiredAt))
                """).run()
            try await sql.raw("""
                INSERT INTO im.group_creation_pages (actor_user_id, operation_id, page_offset, page_fingerprint, members)
                VALUES (\(bind: senderUUID), \(bind: expiredOp), 0, '{"p":0}'::jsonb, '["u1"]'::jsonb)
                """).run()

            // 2) 验证未开启 GC 栅栏时直接 DELETE 仍然被 23514 触发器拦截。
            await #expect(throws: (any Error).self) {
                try await sql.raw("DELETE FROM im.room_operation_receipts WHERE operation_id = \(bind: expiredOp)").run()
            }
            await #expect(throws: (any Error).self) {
                try await sql.raw("DELETE FROM im.direct_room_operation_handoffs WHERE operation_id = \(bind: expiredOp)").run()
            }

            // 3) 验证源端回执落库自动完结尚未被后台认领的转发投递任务，并在跨过 35 天后连同导出/收件箱一并回收。
            let profile = try forwardImportTestProfile()
            let limits = try MessageCommandLimits(maxUTF8Bytes: 128)
            let sendService = SendMessageService(
                store: PolicyAuthorizedTestWriteStore(
                    database: database,
                    controlDatabase: database,
                    store: PostgresRoomWriteStore(database: database),
                    shardID: "room-a",
                    epoch: 0
                ),
                capacityProfile: profile,
                limits: limits,
                now: { expiredAt }
            )
            guard case .accepted(let sourceMsg) = try await sendService.send(
                .init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "forward gc test")
            ) else {
                Issue.record("expected source message accepted")
                return
            }
            let export = try await PostgresForwardExportStore(database: database).prepare(
                actorUserID: senderID,
                operationID: .init(uuid: UUID()),
                source: .init(roomID: roomID, messageID: sourceMsg.messageID, revision: .init(1)),
                sourceRoute: .init(shardID: "room-a", epoch: 0),
                targetRoomID: .init(uuid: targetRoomUUID),
                targetRoute: .init(shardID: "room-a", epoch: 0),
                now: expiredAt
            )
            // 初始存在一条 pending 投递任务。
            #expect(try await count("im.message_forward_delivery_jobs WHERE export_id = '\(export.intent.exportID.uuidString)' AND state = 'pending'", on: sql) == 1)

            let terminalReceipt = try ForwardTerminalReceipt(
                export: export,
                outcome: .rejected(code: "FORBIDDEN")
            )
            try await PostgresForwardReceiptStore(database: database).record(terminalReceipt, now: expiredAt)

            // 记录源端回执后，未认领的 pending 投递任务立即转入 completed，且 export.delivery_completed_at 同步盖章。
            #expect(try await count("im.message_forward_delivery_jobs WHERE export_id = '\(export.intent.exportID.uuidString)' AND state = 'completed'", on: sql) == 1)
            #expect(try await count("im.message_forward_exports WHERE export_id = '\(export.intent.exportID.uuidString)' AND delivery_completed_at IS NOT NULL", on: sql) == 1)

            let inbox = PostgresForwardInboxStore(database: database)
            try await inbox.receive(export, now: expiredAt)
            try await sql.raw("""
                UPDATE im.message_forward_inbox
                SET state = 'rejected', error_code = 'FORBIDDEN', completed_at = \(bind: expiredAt)
                WHERE export_id = \(bind: export.intent.exportID)
                """).run()

            // 种入第二梯队追加表（policy_authorization_changes/outbox、user_state_event_receipts、durable_work_replay_audit、account_password_authentication_audit）过期记录。
            let digest32 = Data(repeating: 0x11, count: 32)
            let sampleBytes = Data([0x08, 0x01])
            try await sql.raw("""
                INSERT INTO im.policy_authorization_scopes (scope_key, revision)
                VALUES ('social:gc-test', 2)
                """).run()
            try await sql.raw("""
                INSERT INTO im.policy_authorization_changes
                    (operation_key, scope_key, fingerprint, command, expected_revision, next_revision, committed, receipt, created_at, committed_at)
                VALUES ('op:expired', 'social:gc-test', \(bind: digest32), '{"k":1}'::jsonb, 1, 2, true, \(bind: sampleBytes), \(bind: expiredAt), \(bind: expiredAt))
                """).run()
            try await sql.raw("""
                INSERT INTO im.policy_authorization_outbox
                    (operation_key, scope_key, revision, created_at, published_at)
                VALUES ('op:expired', 'social:gc-test', 2, \(bind: expiredAt), \(bind: expiredAt))
                """).run()
            try await sql.raw("""
                INSERT INTO im.user_state_event_receipts
                    (user_id, source_event_id, projection_kind, payload, projection_payload, source_created_at, user_sync_sequence)
                VALUES (\(bind: senderUUID), \(bind: expiredOp), 'room_head', \(bind: sampleBytes), NULL, \(bind: expiredAt), 1)
                """).run()
            try await sql.raw("""
                INSERT INTO im.durable_work_replay_audit
                    (operation_id, operator_principal, target_kind, source_event_id, reason_code, requested_at, outcome)
                VALUES (\(bind: expiredOp), 'ops-admin', 'media_scan', \(bind: UUID()), 'dependency_recovered', \(bind: expiredAt), 'requeued')
                """).run()
            try await sql.raw("""
                INSERT INTO im.account_password_authentication_audit
                    (event_id, outcome, user_id, device_id, occurred_at)
                VALUES (\(bind: expiredOp), 'assertion_succeeded', \(bind: senderUUID), \(bind: UUID()), \(bind: expiredAt))
                """).run()

            // 4) 运行控制面维护：所有超过 35 天的终态控制面、转发与第二梯队追加台账被回收，2 天前的新鲜回执全部保留。
            let housekeeping = PostgresControlPlaneHousekeepingStore(database: database)
            let report = try await housekeeping.purgeTerminal(
                now: now,
                retention: 86_400,
                idempotencyRetention: IdempotencyPolicy.minimumServerRetention,
                limit: 1_024
            )
            #expect(report.purgedIdempotencyRows >= 11)
            #expect(try await count("im.room_operation_receipts", on: sql) == 1)
            #expect(try await count("im.account_operation_receipts", on: sql) == 1)
            #expect(try await count("im.direct_room_operation_handoffs", on: sql) == 1)
            #expect(try await count("im.forward_plan_operations", on: sql) == 1)
            #expect(try await count("im.group_creation_pages", on: sql) == 0)
            #expect(try await count("im.group_creation_operations", on: sql) == 0)
            #expect(try await count("im.message_forward_delivery_jobs", on: sql) == 0)
            #expect(try await count("im.message_forward_export_receipts", on: sql) == 0)
            #expect(try await count("im.message_forward_exports", on: sql) == 0)
            #expect(try await count("im.message_forward_inbox", on: sql) == 0)
            #expect(try await count("im.policy_authorization_outbox", on: sql) == 0)
            #expect(try await count("im.policy_authorization_changes", on: sql) == 0)
            #expect(try await count("im.user_state_event_receipts", on: sql) == 0)
            #expect(try await count("im.durable_work_replay_audit", on: sql) == 0)
            #expect(try await count("im.account_password_authentication_audit", on: sql) == 0)
        }
    }

    @Test("离线推送富化接口准确统计非免打扰会话的未读消息角标")
    func offlinePushUnreadBadgeCountsUnmutedVisibleMessages() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_760_100_000)
            let profile = try forwardImportTestProfile()
            let writeStore = PolicyAuthorizedTestWriteStore(
                database: database,
                controlDatabase: database,
                store: PostgresRoomWriteStore(database: database),
                shardID: "room-a",
                epoch: 0
            )
            let sendService = SendMessageService(
                store: writeStore,
                capacityProfile: profile,
                limits: try .init(maxUTF8Bytes: 128),
                now: { now }
            )

            // sender 在房间 1 连发 2 条消息，memberTwo 自己发 1 条（本人发送不应计入 memberTwo 未读角标）。
            guard case .accepted(let firstMsg) = try await sendService.send(
                .init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "hello 1")
            ),
            case .accepted(let secondMsg) = try await sendService.send(
                .init(roomID: roomID, actorUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "hello 2")
            ),
            case .accepted = try await sendService.send(
                .init(roomID: roomID, actorUserID: .init(uuid: memberTwoUUID), clientMessageID: .init(uuid: UUID()), text: "my own reply")
            ) else {
                Issue.record("expected test messages accepted")
                return
            }

            let resolver = PostgresPushNotificationResolver(database: database)
            let initialResolved = try await resolver.resolve(
                actorUserID: .init(uuid: memberTwoUUID),
                request: .init(roomID: roomID, messageID: secondMsg.messageID),
                now: now
            )
            #expect(initialResolved.badgeCount == 2)
            let snapshots = try PostgresRoomRecoveryStore(database: database)
            let viewer = UserID(uuid: memberTwoUUID)
            guard case .state(let before)? = try await snapshots.states(roomIDs: [roomID], actorUserID: viewer)[roomID] else {
                Issue.record("expected room state alongside notification"); return
            }
            #expect(before.unreadCount == 2)

            // memberTwo 已读推进到第一条消息后，剩余未读角标降为 1。
            try await sql.raw("""
                INSERT INTO im.room_read_receipts (room_id, user_id, read_through_room_sequence, updated_at)
                VALUES (\(bind: roomUUID), \(bind: memberTwoUUID), \(bind: Int64(firstMsg.roomSequence)), \(bind: now))
                """).run()
            let afterPartialRead = try await resolver.resolve(
                actorUserID: .init(uuid: memberTwoUUID),
                request: .init(roomID: roomID, messageID: secondMsg.messageID),
                now: now
            )
            #expect(afterPartialRead.badgeCount == 1)
            guard case .state(let partial)? = try await snapshots.states(roomIDs: [roomID], actorUserID: viewer)[roomID] else {
                Issue.record("expected room state after partial read"); return
            }
            #expect(partial.unreadCount == 1)

            // 将该会话设为免打扰后，未读角标自动排除免打扰会话（降为 0）。
            try await sql.raw("""
                INSERT INTO im.user_room_preferences (revision, user_id, room_id, mute_until, updated_at)
                VALUES (1, \(bind: memberTwoUUID), \(bind: roomUUID), \(bind: now.addingTimeInterval(3_600)), \(bind: now))
                """).run()
            let afterMuted = try await resolver.resolve(
                actorUserID: .init(uuid: memberTwoUUID),
                request: .init(roomID: roomID, messageID: secondMsg.messageID),
                now: now
            )
            #expect(afterMuted.isRoomMuted == true)
            #expect(afterMuted.badgeCount == 0)
        }
    }
}

private struct ArchivePartitionNameRow: Decodable {
    let name: String
}
