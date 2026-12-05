# Room Virtual Actor C0 capability and DTO catalog

Source: clean `f1cdd78d6a21bf0ae23da627c0710c65115236aa` business tree, inspected from `8839f6709e961853d377a2b60ba7231c325fc6b4`. This is a migration input, not an implemented Actor contract. Signature references below are the **existing** Swift APIs; their exact declarations appear in the appendix. `C` means command, `Q` query, `K` creation/coordinator, `W` worker. Package ownership follows the task cards. `P` means a durable operation identity exists; retry the *same* identity after an unknown result and reconcile from persistence. `R` means a read may be retried after fresh authorization. `N` means no replay-safe command identity is present; never infer that a lost response means no commit. A source call can throw even when an outcome enum also carries business rejection.

2026-10-10 清理说明：本目录保留原业务树签名作为迁移输入。下文 `ForwardMessagesService` 及其独立持久化编排已移出生产代码；对应旧测试编排器、持久化适配层及 `OwnerValidatedForwardMessageWriteStore` 也已在 2026-10-11 删除。当前同 Owner 转发入口为 `ActorForwardPairDomainExecutor`，资源、时钟、修订与媒体引用回归使用当前执行路径。

2026-10-11 清理说明：历史清单中的 `OwnerValidatedRoomWriteStore`、`AtomicRoomWriteBatchStore` 及跨房间原子追加入口已删除。当前消息发送由房间 Actor 独立排序、Policy Owner 授权、sendOperation 房间轮次独立提交；对应旧接口及失效 DTO 已从当前清单移除；历史签名通过 Git 历史追溯。

2026-10-11 拒绝结果退役：`direct_message_denials` 及其读写、重放路径已删除，建库与启动校验统一为 `im-current-76`。消息发送拒绝仅返回业务结果，不生成持久发送回执；私有提示仍作为独立呈现事实保留。下文历史拒绝回执签名不是当前协议。

2026-10-11 消息变更入口退役：`OwnerValidatedMessageMutationStores.swift` 中编辑、撤回和表情变更的三套归属接口及存储分支已删除；当前 Actor 路径通过持有 activation scope 的存储执行，权限、修订和业务事务校验保留。无调用方的 `readerCandidatesOwnerValidated` 已从代码和当前接口清单删除。

## Existing capabilities to freeze as distinct wire cases

Resource additions are tracked separately from the original frozen signatures. Q10 has an authenticated Account HTTP read route and a ClientKit reader; C19 has Account command/recovery routes, permanent server closure, a ClientKit submission port and durable intent engine. Client consumption of closure proofs, App composition/presentation/management and the group-avatar upload capability remain pending:

| Case | Input/result | Identity, permission and recovery | Owner |
| --- | --- | --- | --- |
| C19 group avatar mutation/recovery | `GroupAvatarCommand` → `GroupCapabilitiesOutcome<GroupAvatarChange>` via administration/groupAvatar; `GroupAvatarRecoveryRequest` → `GroupAvatarRecoveryResult` via administration/groupAvatarRecovery | P; actor + `GroupAvatarOperationID`, room + expected revision + set/remove media. Activation-fenced mutation appends revision-only event and immutable receipt. Recovery serializes query/close with mutation, retains original receipts, and fences late writes with permanent closure. | D2; W31 |
| Q10 group avatar visibility | `ActorGroupAvatarVisibilityWire` → `ActorGroupAvatarVisibilitySnapshotWire` | R; active membership, logical avatar state/generation, activation and observation deadline. Control verifies device; provider-neutral delivery remains outside the room lane and is followed by fresh authority checks. | D5 |

The DTO register additionally includes the nine group-avatar intent, receipt, presentation and Actor types; their member semantics are documented in source. The counts below describe the original frozen register.

| Case | Existing method and input → result | Stable identity / payload identity | Retry; authorization and transaction boundary | Owner; mapper |
| --- | --- | --- | --- | --- |
| C1 send | `RoomWriteStore.accept(SendMessageCommand, CapacityProfile, AcceptanceIdentifiers, Date) → SendMessageOutcome`; runtime uses `RoomRefMessagingClient` durable send operations | `ClientMessageID` scoped by sender+room; request fingerprint includes text/media/entities/reply/forward reference. Generated acceptance/event IDs are local execution data. | P; authenticated sender, current control policy, room membership and media checks; message/room/admission/outbox transaction plus activation fence. | D1; Core command and Server outcome/request to Contracts wire. |
| C2 send batch | `PostgresMessageSendOperationStore.executePreparedRoomSend` 执行同房间已准备消息，返回逐项 `RoomMessagingResult`。 | 每条消息独立身份与成功记录。 | 同房间串行、独立事务；提交不确定时按原身份恢复。 | 房间 Actor 内部批量执行，不提供跨房间原子提交接口。 |
| C3 edit | `MessageEditStore.edit(EditMessageCommand, CapacityProfile, EventID, Date) → MessageEditOutcome` | `MessageEditOperationID`; message ID, expected revision, replacement text/limit. | P; author and revision under room transaction, admission/event and content-review enqueue. | D1; Core command, Server outcome. |
| C4 withdraw | `MessageWithdrawalStore.withdraw(WithdrawMessageCommand, CapacityProfile, EventID, Date) → MessageWithdrawalOutcome` | `MessageWithdrawalOperationID`; message ID + expected revision. | P; author/revision, message tombstone/event/admission atomically. | D1; Core command, Server outcome. |
| C6 special account send | `SpecialAccountMessagingStore.authorizeOutbound` + ordinary send + `record(TrustedSpecialAccountMessage, ..., SendMessageOutcome, Date)` | Send `ClientMessageID`; audit record is coupled to accepted send identity. | P only if audit reconciliation is retained; account resolution/control authorization outside room; room-scoped audit needs fenced command. | D1+D4; Server trusted request and result. |
| C7 membership | `RoomMembershipStore.change(ChangeRoomMembershipCommand, CapacityProfile, EventID, Date) → RoomMembershipChangeOutcome` | `MembershipOperationID`; target/action/expected membership revision. | P; fresh control identity snapshot, owner/member permission and revision, membership/event/outbox transaction. | D2; Core command, Server outcome. |
| C8–C11 group capability | `GroupCapabilitiesStore.setPinnedMessage / setAnnouncement / setRolePermissions / changeMemberRole` | `PinnedMessageOperationID` / `GroupAnnouncementOperationID` / `GroupPermissionOperationID` / `GroupRoleOperationID`; each command carries room and content or expected revision. | P; group role policy and member revision must be checked in transaction; room event/admission and operation receipt fenced. | D2; four separate Core command/result wire variants. |
| C12 moderation | `ModerationStore.apply(ModerationCommand, CapacityProfile, EventID, Date) → ModerationOutcome` | `ModerationOperationID`; action, target/message, expected message revision, reason. | P; role and content revision in room transaction. | D2; Core command, Server outcome. |
| C13 trusted review apply | `TrustedSafetyModerationStore.applyTrustedSafety` and `ContentReviewStore.stageViolation` | `ModerationOperationID` derived from durable review job/message version; job lease alone is not room write qualification. | P for room effect; trusted principal sealed at worker adapter, content version and room fence before completing review job. | D2 handler, D6 worker adapter; separate trusted wire case. |
| C14 group nickname | `ProfilePresentationManaging.updateOwnGroupNickname(UserID, RoomID, GroupNicknameOperationID, ProfileRevision?, String?) → GroupMemberPresentation` | `GroupNicknameOperationID`; expected revision and normalized nickname. | P; authenticated current member, revision; nickname + operation row under room fence. | D2, I1 Account HTTP; Server parameter mapper, Core result leaf already Codable. |
| Q1 group nicknames | `groupNicknames(UserID, RoomID, UserID?, Int) → GroupNicknamePage` | none; cursor+limit. | R; room-member candidate scan, not a display grant. Account reauthorizes each target through ResourceProfilePresentationService, with viewer/device lease and a public maximum of 100. | D2; internal page wrapper mapper; raw page must not be returned over HTTP. |
| C15 read receipt | `ReadReceiptStore.record(RecordReadReceiptCommand, Date) → ReadReceiptOutcome`; batch `recordBatch([ReadReceiptRecordRequest]) → [ReadReceiptRecordResult]` | `ReadReceiptOperationID`; room/read-through sequence. | P; room membership and head bounds; room receipt and operation rows fenced. Batch keeps per-row failure contract, not send-style global rollback. | D3; Core command, Server outcome/batch wrapper. |
| Q2 readers | `ReadReceiptStore.readers(RoomID, MessageID, UserID, String?, Int) → ReadReceiptReadersPage`; candidate/visibility split | none; cursor/page size. | R; message room visibility, read-receipt preference and public identity control recheck. | D3; Core page mapper, no reader identities cached indefinitely. |
| Q3 event pull/subscribe | `GroupEventLogStore.pull/subscribe` | durable `afterRoomSequence`; subscription interest is ephemeral. | R; membership and log floor at query; Gateway owns socket and resubscription, Actor owns logical query/interest. | D3; Server page/subscription mapper; NATS hint remains advisory. |
| Q4 member directory | `RoomMembershipDirectoryStore.list(RoomMembershipDirectoryRequest) → RoomMembershipDirectoryPage` | cursor and membership revision, no operation ID. | R; room membership/visibility and revision in query turn. | D3; Server request/page mapper. |
| Q5 role baseline | `GroupRolePolicyBaselineReading.readRolePolicyBaseline(RoomID, UserID) → GroupRolePolicyBaseline` | none. | R; group reader authorization; preserve revision. | D3; Core baseline mapper. |
| Q6 latest visible | `RoomLatestVisibleReading.latestVisible([RoomID], UserID) → [RoomID: RoomLatestVisibleResult]` | none; up to 100 rooms in existing recovery path. | R; per-room authorization and partial failure, retain collection SQL/batching. | D3; Server result mapper. |
| Q7 room state/sync | `RoomStateReading.states([RoomID], UserID) → [RoomID: RoomStateReadResult]`; `RoomRecoveryCommandHandling.batch(IMRoomSyncStateBatch, UserID) → IMEnvelope` | cursor/snapshot revision, no operation ID. | R; per-room membership/owner validation, partial unavailable distinct from empty. | D3; Server read result and protobuf boundary mapper. |
| Q8 user room directory | `UserRoomDirectoryReading.rooms(UserID, RoomID?, Int) → UserRoomDirectorySlice` | pagination cursor. | R; user projection/control boundary with room topology lookup; do not activate every room just to enumerate. | D3; Server slice mapper. |
| K1 direct open | `DirectMessagingStore.open(OpenDirectRoomCommand, CapacityProfile, String, RoomID, Date) → OpenDirectRoomOutcome` | `DirectRoomOperationID`; unordered user pair and preallocated stable room ID. | P; creation coordinator before activation, pair lock and bootstrap transaction; subsequent room writes require token. | D4; Core command, Server outcome. |
| K2 group create | `GroupCreationOperationHandling.finalize(GroupCreationIntent, Date, deadline) → GroupCreationOperationResult` | `GroupRoomOperationID`; title/class/member set and allocated room ID. | P; creation bootstrap plus control intent/manifest; no ordinary missing-room activation. | D4; Core command, Server outcome. |
| K3 staged group | `GroupCreationOperationHandling.begin/append/finalize/recover` + `GroupRoomBootstrapExecuting.stageControlValidatedAudience/createProvenGroup` | `GroupRoomOperationID`; frozen manifest/member pages and fixed room ID. | P; control draft/intent, room bootstrap and resume idempotently; append/freeze/cancel are coordinator operations. | D4; distinct stage wire cases and Server draft/import/outcome mappers. |
| K4 invite create/revoke | `GroupInvitationStore.create/revoke` + `GroupInviteDirectory.prepare/finalize` | `GroupInviteOperationID`; token digest, room, policy/expiry. | P; global directory and room invite state coordinated, fresh room membership/role check. | D4; Server persistence DTO, Core invite result; never put secret token in logs. |
| K5 invite preview/submit | `GroupInvitationStore.preview/submit` | submit token digest + applicant + durable request identity in persistence request; preview is read. | Preview R, submit P by stored request/receipt; control quota/identity and target room acceptance separated. | D4; Server request/outcome mapper. |
| K6 join decide/cancel | `GroupInvitationStore.approve/reject/cancel/pendingRequests` | `GroupJoinDecisionOperationID` for approve/reject; cancel uses persistent request state. | P for decisions; reviewer role, global quota, membership/event and request state atomic where applicable; pending query R. | D4; Server outcome/record page mapper. |
| C16 same-store forward | `ForwardMessagesHandling.forward(UserID, ForwardMessagesCommand) → [ForwardMessageResult]`; target `acceptForwardOwnerValidated` | `MessageForwardOperationID` for request; **each source×target** gets durable `target_client_message_id` and result row. | P per pair; acquire two-room reservation, source visibility and target acceptance under same-store single transaction with both activation fences; siblings independently succeed/fail. | D5; Core command/result mapper; internal source read stays server side. |
| C17 forward replay repair | `ForwardMessagesService.clientMessageID/replayedResults/markResult` private methods | same operation + source message + target room pair; saved source room/revision and target client message ID. | P per pair; replay read may batch, but missing `result_message_id` repair must use per-pair reservation/fences, including historical success. | D5; no public raw SQL wire case. |
| C18 cross-owner forward/import | `CrossOwnerForwarding.forward(...) → CrossOwnerForwardOutcome`; `ForwardImportEndpoint.deliver` | `MessageForwardOperationID` and export/inbox/receipt identities; target acceptance uses original target client ID. | P; durable export/delivery/receipt workflow and target import under target room fence; source authorization remains anchored to source snapshot. | D5; Server export/import DTO mapper. |
| Q9 media message visibility | `MediaDownloadTargetResolving.downloadTarget(UserID, DeviceID, MediaID, MediaMessageLocation?) → ResourceTransferPlan` | none for authorization query; grant/session has own ID. | R only before grant; control device/account then owner message/membership/content snapshot, lock/recheck before issue and exchange; `message=nil` is media domain path. | D5, I1 HTTP; wire result is authorization decision/locator, never provider target/secret. |
| W1 forward delivery/media recovery | `ForwardDeliveryWorker.runOnce`, `ForwardMediaImportWorker.runOnce`, export/inbox/receipt stores and compactors | durable export/inbox/receipt/media import job IDs and leases. | P via workflow receipt; scanner/claim external, target import/accepted message uses room turn/fence. | D5; worker adapter and import wire mapper. |
| W2 retention | `PostgresRoomLogRetentionStore.trimRoomLog(token:mode:window:now:) → RoomLogTrimReport` | exact room activation token; monotonic floor requires re-evaluating current readers. | Candidate scan is read-only; floor update and event deletion commit in one activation-fenced room maintenance turn. | D6; local worker, no public client case. |
| W3 content review | `ContentReviewStore.claimPending/validateAndRenew/resolve/stageViolation/scheduleRetry` | message version + durable review job lease; trusted moderation command identity. | claim/retry external; room fact apply P and fenced; never mark job complete before apply. | D6 adapter, D2 moderation. |
| W4 housekeeping | `ControlPlaneHousekeepingStore.purgeTerminal(Date, TimeInterval, TimeInterval, Int) → ControlPlaneHousekeepingReport` | rotation cursor; per-row existing business operation identity. | N batch; split room-owned operation/content-review cleanup into fenced maintenance, keep user/control/outbox cleanup external with minimum idempotency retention. | D6 after C0 extraction. |

Control/user-domain methods deliberately outside room command dispatch: `setStrangerMessagePermission`, `setUserAddPermission`, `ReadReceiptStore.setPreferences`, contact alias update, profile/account disable, conversation pin/archive/mute, favorites, user sync and media upload/provider byte transfer. They can alter **authorization decisions** and require fresh policy/version checks by an activated room, but their own authoritative rows are not room facts. A message media download with a message locator is Q9 even though grant/session rows are media-domain writes. See [writer ledger](writer-ledger.md) for precise tables.

## Serialization and mapper rule

The DTO index records each current declaration and its actual target. Core commands and operation values vary in serialization: `SendMessageCommand` and `GroupCreationIntent` are `Codable`, while `ForwardMessageResult` is only `Sendable`. Authenticated façades and outcomes live across `IMServerContracts` and `IMServerApplication`; check the indexed declaration before using a value as wire data. Actor wire types remain explicit and versioned, and the owning application layer maps associated-value outcomes and errors. No database connection, provider target, closure, control grant, or actor ID crosses RPC.

`RoomID`/`UserID`/`MessageID`/`EventID` are `IMCore/Identifiers.swift` aliases of `Identifier<Tag>`; domain operation IDs are aliases there too. The [DTO type register](dto-types.json) resolves all **124 distinct named parameter/result types** in the exact signatures plus nested payload and façade types (231 entries total) to target, file and line. It also lists source member declarations/cases and records whether the type explicitly conforms to `Codable` (75 of 231 do; identifier aliases inherit generic conformance). Member extraction is a review aid: computed properties and nested type semantics still require reading source. Protobuf `IM*` types are generated in the Server target and are `Sendable`, not Swift `Codable`. A `false` flag means a mapper is required for Contracts JSON/binary Codable envelopes even if an existing protobuf serializer exists. The exact Swift signatures are preserved below so the C0 wire contract can be reviewed against the current API.

## Exact existing protocol signatures

Source extraction lists declared methods, not extension defaults or runtime coverage. Line numbers are from the frozen source tree. Public service façades that construct IDs/time/limits and call these protocols remain owned by their D package. The owner-validated variants are infrastructure adapters, not additional user capabilities.
## RoomLatestVisibleReading (PostgresRoomLatestVisibleStore.swift:12)
- `func latestVisible(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomLatestVisibleResult]`
## ContentReviewStore (IMServerApplication/ContentReviewWorker.swift:152)
- `func claimPending(now: Date, leaseDuration: TimeInterval, limit: Int) async throws -> [ContentReviewLease]`
- `func validateAndRenew(_ lease: ContentReviewLease, now: Date, leaseDuration: TimeInterval) async throws -> ContentReviewLeaseValidation`
- `func resolve(_ lease: ContentReviewLease, verdict: ContentReviewVerdict, now: Date) async throws -> Bool`
- `func stageViolation(_ lease: ContentReviewLease, finding: ContentReviewFinding) async throws -> Bool`
- `func scheduleRetry(_ lease: ContentReviewLease, disposition: DurableRetryDisposition, now: Date) async throws`
## ControlPlaneHousekeepingStore (ControlPlaneHousekeepingWorker.swift:45)
- `func purgeTerminal( now: Date, retention: TimeInterval, idempotencyRetention: TimeInterval, limit: Int ) async throws -> ControlPlaneHousekeepingReport`
## CrossOwnerForwarding (CrossOwnerForwardService.swift:16)
- `func forward(actor: UserID, operation: MessageForwardOperationID, source: ForwardMessageReference, sourceRoute: RoomShardRoute, target: RoomID, targetRoute: RoomShardRoute) async throws -> CrossOwnerForwardOutcome`
## DirectMessagingStore (DirectMessagingService.swift:119)
- `func open( command: OpenDirectRoomCommand, capacityProfile: CapacityProfile, roomShardID: String, roomID: RoomID, now: Date ) async throws -> OpenDirectRoomOutcome`
- `func setUserAddPermission( command: SetUserAddPermissionCommand, now: Date ) async throws -> SetUserAddPermissionOutcome`
## ForwardExportDelivering (ForwardDeliveryWorker.swift:6)
- `func deliver(_ export: ForwardExport) async throws -> ForwardTerminalReceipt?`
## ForwardMessagesHandling (ForwardMessagesService.swift:7)
- `func forward(actorUserID: UserID, command: ForwardMessagesCommand) async throws -> [ForwardMessageResult]`
## ForwardWorkReplayStore (ForwardWorkOperatorReplay.swift:60)
- `func replay(_ command: ForwardWorkReplayCommand, operatorPrincipal: String, now: Date) async throws -> DurableWorkReplayResult`
## GroupCreationOperationHandling (IMServerContracts/HTTPOperationHandling.swift)
- `func begin(_ intent: GroupCreationIntent, now: Date) async throws -> GroupCreationOperationResult`
- `func append(_ request: GroupCreationAppendRequest, now: Date) async throws -> GroupCreationOperationResult`
- `func finalize(_ intent: GroupCreationIntent, now: Date, deadline: ContinuousClock.Instant) async throws -> GroupCreationOperationResult`
- `func recover(_ request: GroupCreationRecoveryRequest, now: Date) async throws -> GroupCreationOperationResult`
## GroupCapabilitiesStore (GroupCapabilitiesService.swift:8)
- `func setPinnedMessage(actorUserID: UserID, command: PinnedMessageCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<PinnedMessage>`
- `func setAnnouncement(actorUserID: UserID, command: GroupAnnouncementCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<GroupAnnouncement>`
- `func setRolePermissions(actorUserID: UserID, command: GroupRolePermissionsCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<GroupRolePermissionsChange>`
- `func changeMemberRole(actorUserID: UserID, command: GroupMemberRoleCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<GroupMemberRoleChange>`
## GroupEventLogStore (GroupEventLogService.swift:150)
- `func pull(roomID: RoomID, actorUserID: UserID, afterRoomSequence: UInt64, pageSize: Int) async throws -> GroupEventLogPage`
- `func subscribe(roomID: RoomID, actorUserID: UserID) async throws -> GroupEventSubscription`
## GroupInvitationStore (GroupInvitationService.swift:328)
- `func create(_ request: GroupInviteCreatePersistenceRequest) async throws -> StoredGroupInvite`
- `func activeInvites(roomID: RoomID, actorUserID: UserID, now: Date) async throws -> [StoredGroupInvite]`
- `func revoke(inviteID: GroupInviteID, roomID: RoomID, actorUserID: UserID, operationID: GroupInviteOperationID, now: Date) async throws`
- `func preview(tokenDigest: Data, applicantUserID: UserID, now: Date) async throws -> GroupInvitePreviewPersistenceOutcome`
- `func submit(_ request: GroupJoinSubmissionPersistenceRequest) async throws -> GroupJoinSubmissionPersistenceOutcome`
- `func pendingRequests(roomID: RoomID, reviewerUserID: UserID, cursor: String?, pageSize: Int, now: Date) async throws -> GroupJoinRequestRecordPage`
- `func approve(roomID: RoomID, requestID: GroupJoinRequestID, reviewerUserID: UserID, operationID: GroupJoinDecisionOperationID, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupJoinApprovalPersistenceOutcome`
- `func cancel(roomID: RoomID, requestID: GroupJoinRequestID, applicantUserID: UserID, now: Date) async throws -> GroupJoinRequestRecord`
- `func reject(roomID: RoomID, requestID: GroupJoinRequestID, reviewerUserID: UserID, operationID: GroupJoinDecisionOperationID, now: Date) async throws -> GroupJoinDecisionPreparationOutcome`
## GroupInviteCreationRecoveryStoring (IMServerApplication/GroupInviteCreationRecoveryWorker.swift:37)
- `func claim(limit: Int, now: Date, lease: TimeInterval, maximumActiveInvitesPerRoom: Int) async throws -> [GroupInviteCreationRecoveryClaim]`
- `func fail(_ claim: GroupInviteCreationRecoveryClaim, reason: GroupInviteCreationRecoveryFailure, retryAt: Date?, now: Date) async throws -> Bool`
## GroupInviteCreationResuming (IMServerApplication/GroupInviteCreationRecoveryWorker.swift:65)
- `func resumeCreation(_ intent: GroupInviteCreationIntent, now: Date) async throws`
## GroupInviteDirectory (GroupInviteDirectory.swift:36)
- `func prepare(_ request: GroupInviteCreatePersistenceRequest) async throws -> GroupInviteCreationIntent`
- `func finalize(_ intent: GroupInviteCreationIntent, now: Date) async throws`
- `func resolve(tokenDigest: Data) async throws -> GroupInviteLocation?`
- `func readyInvites(roomID: RoomID, inviteIDs: Set<GroupInviteID>) async throws -> Set<GroupInviteID>`
## GroupRoomBootstrapExecuting (IMServerApplication/Room/RoomBootstrapExecutionPorts.swift)
- `func stageControlValidatedAudience(intent: GroupRoomCreationIntent, page: GroupRoomCreationManifestPage, now: Date) async throws`
- `func createProvenGroup(intent: GroupCreationIntent, placement: GroupRoomCreationIntent, capacityProfile: CapacityProfile, now: Date) async throws -> GroupCreationOperationResult`
## GroupRolePolicyBaselineReading (IMServerContracts/GroupRolePolicyBaseline.swift)
- `func readRolePolicyBaseline(roomID: RoomID, actorUserID: UserID) async throws -> GroupRolePolicyBaseline`
## MediaDownloadTargetResolving (MediaEdgeDownloadService.swift:8)
- `func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation?) async throws -> ResourceTransferPlan`
## MediaDownloadSessionStore (MediaProviderSessionService.swift:74)
- `func claimDownload( requesterUserID: UserID, deviceID: DeviceID, downloadSessionID: MediaDownloadSessionID, now: Date, leaseDuration: TimeInterval ) async throws -> ClaimedMediaDownload`
- `func completeDownload(_ claim: ClaimedMediaDownload, now: Date) async throws`
- `func releaseDownload(_ claim: ClaimedMediaDownload) async throws`
## MediaStore (MediaService.swift:6)
- `func requestDownload(requesterUserID: UserID, deviceID: DeviceID, mediaID: MediaID, expiresAt: Date, now: Date) async throws -> MediaDownloadGrant`
## ModerationStore (ModerationService.swift:141)
- `func apply(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> ModerationOutcome`
## TrustedSafetyModerationStore (ModerationService.swift:241)
- `func applyTrustedSafety(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> ModerationOutcome`
## ProfilePresentationManaging (ProfilePresentationService.swift:7)
- `func contactAliases(ownerUserID: UserID, afterTargetUserID: UserID?, limit: Int) async throws -> ContactAliasPage`
- `func updateContactAlias(ownerUserID: UserID, targetUserID: UserID, operationID: ContactAliasOperationID, expectedRevision: ProfileRevision?, remarkName: String?) async throws -> ContactAlias`
- `func groupNicknames(actorUserID: UserID, roomID: RoomID, afterUserID: UserID?, limit: Int) async throws -> GroupNicknamePage`
- `func updateOwnGroupNickname(actorUserID: UserID, roomID: RoomID, operationID: GroupNicknameOperationID, expectedRevision: ProfileRevision?, nickname: String?) async throws -> GroupMemberPresentation`
## ReadReceiptStore (ReadReceiptContracts.swift)
- `func record(command: RecordReadReceiptCommand, now: Date) async throws -> ReadReceiptOutcome`
- `func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID, cursor: String?, pageSize: Int) async throws -> ReadReceiptReadersPage`
## ReadReceiptReaderVisibilityStore (ReadReceiptContracts.swift)
- `func visibleReaderIdentities( actorUserID: UserID, candidateUserIDs: [UserID] ) async throws -> [UserID: PublicIdentity]`
## PostgresRoomLogRetentionStore
- `func trimRoomLog(token: RoomActivationToken, mode: RoomLogRetentionMode, window: TimeInterval, now: Date, timeouts: RoomActivationSQLTimeouts) async throws -> RoomLogTrimReport`
## RoomMembershipDirectoryStore (RoomMembershipDirectoryContracts.swift)
- `func list(_ request: RoomMembershipDirectoryRequest) async throws -> RoomMembershipDirectoryPage`
## RoomMembershipStore (RoomMembershipService.swift:61)
- `func change( command: ChangeRoomMembershipCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date ) async throws -> RoomMembershipChangeOutcome`
## RoomRecoveryCommandHandling (RoomRecoveryCommandService.swift:6)
- `func list(_ request: IMUserRoomDirectoryList, actorUserID: UserID) async throws -> IMEnvelope`
- `func batch(_ request: IMRoomLatestVisibleBatch, actorUserID: UserID) async throws -> IMEnvelope`
- `func batch(_ request: IMRoomSyncStateBatch, actorUserID: UserID) async throws -> IMEnvelope`
## RoomStateReading (RoomRecoveryReading.swift:17)
- `func states(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomStateReadResult]`
## UserRoomDirectoryReading (RoomRecoveryReading.swift:45)
- `func rooms(actorUserID: UserID, after: RoomID?, limit: Int) async throws -> UserRoomDirectorySlice`
## ControlValidatedRoomMembershipStore (MembershipIdentitySnapshotValidator.swift:56)
- `func changeControlValidated( command: ChangeRoomMembershipCommand, ownerRoute: RoomShardRoute, identitySnapshot: MembershipIdentitySnapshot, capacityProfile: CapacityProfile, eventID: EventID, now: Date ) async throws -> RoomMembershipChangeOutcome`
## RoomWriteStore (IMServerContracts/SendMessageContracts.swift)
- `func accept( command: consuming SendMessageCommand, capacityProfile: CapacityProfile, identifiers: AcceptanceIdentifiers, now: Date ) async throws -> SendMessageOutcome`
## SpecialAccountMessagingStore (SpecialAccountMessagingService.swift:110)
- `func resolveActiveAccount(stableKey: String) async throws -> ResolvedSpecialAccount?`
- `func authorizeOutbound(account: ResolvedSpecialAccount, roomID: RoomID, customerUserID: UserID) async throws`
- `func record( request: TrustedSpecialAccountMessage, account: ResolvedSpecialAccount, roomID: RoomID, outcome: SendMessageOutcome, now: Date ) async throws`

## Existing façade and worker signatures that add IDs, time or coordination

All are in target `IMServer`; DTO target and Codable details are in the type register. Generated `EventID`/clock/capacity arguments in a store signature are **local execution inputs**, not independently supplied by an untrusted wire caller.

| Source | Exact existing method |
| --- | --- |
| `ModerationService.swift:297` | `public func apply(_ request: AuthenticatedModeration) async throws -> ModerationOutcome` |
| `ModerationService.swift:345,361` | `public func apply(_ request: TrustedSafetyRoomControl) async throws -> ModerationOutcome`; `public func apply(_ request: TrustedSafetyModeration) async throws -> ModerationOutcome` |
| `DirectMessagingService.swift:236` | `public func open(actorUserID: UserID, operationID: DirectRoomOperationID, targetUserID: UserID) async throws -> OpenDirectRoomOutcome` |
| `GroupMessagingService.swift:232,291` | `public func create(actorUserID: UserID, operationID: GroupRoomOperationID, title: String, initialMemberUserIDs: [UserID]) async throws -> CreateGroupRoomOutcome`; `public func createStaged(actorUserID: UserID, operationID: GroupRoomOperationID, title: String, stagedMemberCount: Int) async throws -> CreateGroupRoomOutcome` |
| `IMServerContracts/HTTPOperationHandling.swift:26` | `GroupCreationOperationHandling.begin/append/finalize/recover` takes `GroupCreationIntent`, `GroupCreationAppendRequest`, or `GroupCreationRecoveryRequest` and returns `GroupCreationOperationResult`; implementation is `PostgresGroupCreationOperationStore`. |
| `GroupInvitationOperationCoordinator.swift` | `submitOperation(_:deadline:)` dispatches create, revoke, submit, cancel and decide through `GroupInvitationOperationIntent.action`. Preview remains a separate read. |
| `MediaProviderSessionService.swift:127` | `public func exchangeDownload(actorUserID: UserID, deviceID: DeviceID, downloadSessionID: MediaDownloadSessionID) async throws -> ResourceTransferPlan` |
| `ForwardDeliveryWorker.swift:94` | `public func runOnce(sourceShardID: String, limit: Int) async throws -> ForwardDeliveryReport` |
| `ForwardMediaImportWorker.swift:131` | `public func runOnce(exportID: UUID) async throws -> ForwardMediaImportOutcome` |
| `IMServerApplication/GroupInviteCreationRecoveryWorker.swift:120` | `public func runOnce(limit: Int = 8) async throws -> GroupInviteCreationRecoveryReport` |
| `IMServerApplication/GroupJoinQuotaRecoveryWorker.swift:31` | `public func runOnce(limit: Int = 8) async throws -> GroupJoinQuotaRecoveryReport` |
| `IMServerApplication/ContentReviewWorker.swift:278` | `public func runOnce(limit: Int) async throws -> ContentReviewReport` |
| `ControlPlaneHousekeepingWorker.swift:102` | `public func runOnce(limit: Int) async throws -> ControlPlaneHousekeepingReport` |
