import Foundation
import Observation
import IMClientKit
import IMCore
import IMRealtimeProtocol

enum ConversationSendOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

protocol ConversationSending: Sendable {
    func send(text: String, media: [MediaReference], in roomID: String) async throws -> ConversationSendOutcome
    func send(text: String, media: [MediaReference], mentions: [MentionTarget], in roomID: String) async throws -> ConversationSendOutcome
    func send(text: String, media: [MediaReference], mentions: [MentionTarget], entities: [MessageEntity], replyTo: MessageReplyReference?, in roomID: String) async throws -> ConversationSendOutcome
}

protocol ConversationSendTracking: Sendable {
    func enqueueTracked(text: String, mentions: [MentionTarget], entities: [MessageEntity], replyTo: MessageReplyReference?, roomID: String) async throws -> UUID
    func sendConfirmations(intentID: UUID) async -> AsyncThrowingStream<OperationExecutionState?, any Error>
}

/// 群已读回执读取能力。
///
/// 回执详情只在用户显式操作之后才去获取，刻意不保存在常规时间线投影中。
protocol GroupReadReceiptReading: Sendable {
    func readers(roomID: String, messageID: String, cursor: String?) async throws -> ReadReceiptReadersPage
}

enum LiveActivityPreferenceUpdateOutcome: Equatable, Sendable { case accepted, queuedForRetry, rejected(code: String) }
protocol LiveActivityPreferenceUpdating: Sendable {
    func update(allowsOnlinePresence: Bool, allowsTypingIndicators: Bool) async throws -> LiveActivityPreferenceUpdateOutcome
}
protocol LiveActivityPreferenceReading: Sendable {
    func preferences() async throws -> LiveActivityPreferences
}

protocol ConversationLiveActivityManaging: Sendable {
    func activate(roomID: String, includesPresence: Bool) async throws -> PresenceState?
    func deactivate(roomID: String, includesPresence: Bool) async
    func setTyping(roomID: String, isTyping: Bool) async throws
    func nextEvent() async throws -> LiveActivityEvent
}

enum MessageWithdrawalOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

/// 面向界面的消息撤回边界。
///
/// 实现必须在尝试传输之前先把操作持久化，使连接中断不会导致意图丢失。
protocol MessageWithdrawing: Sendable {
    func withdraw(messageID: String, in roomID: String, expectedMessageRevision: UInt64) async throws -> MessageWithdrawalOutcome
}

enum MessageEditOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

/// 面向界面的消息编辑边界。
///
/// 调用方从自己的持久化投影中取得修订号；作者身份与冲突判定仍以服务端为权威。
protocol MessageEditing: Sendable {
    func edit(messageID: String, in roomID: String, expectedMessageRevision: UInt64, text: String) async throws -> MessageEditOutcome
}
protocol MessageMutationManaging: Sendable {
    func mutationUpdates(roomID:String) async throws -> AsyncThrowingStream<[MessageMutationSnapshot],any Error>
    func resumeMutationConfirmation(workID:UUID) async throws
}

enum ReadReceiptReportOutcome: Equatable, Sendable {
    case recorded
    case alreadyRecorded
    case queuedForRetry
    case rejected(code: String)
}

protocol ConversationReadReporting: Sendable {
    func recordReadThrough(roomID: String, roomSequence: UInt64) async throws -> ReadReceiptReportOutcome
}

protocol ConversationReadSyncManaging: ConversationReadReporting {
    func readSyncUpdates(roomID: String) async throws -> AsyncThrowingStream<ReadReceiptTrackingSnapshot, any Error>
    func resumeReadConfirmation(roomID: String) async throws
    func archiveUnavailableRead(workID: UUID) async throws
    func restoreReadArchive(workID: UUID) async throws
}

enum ConversationCapabilityOutcome: Equatable, Sendable { case accepted, queuedForRetry, rejected(code: String) }

/// 面向界面的会话展示状态变更边界。
///
/// 这是私有用户维度状态；重连之后，权威来源仍是服务端投影，而不是列表上的乐观改动。
protocol ConversationStateChanging: Sendable {
    func setState(roomID: String, isPinned: Bool, isArchived: Bool, muteUntil: Date?) async throws -> ConversationCapabilityOutcome
}


protocol GroupMessagePinning: Sendable {
    func pinBaseline(roomID:String,messageID:String) async throws -> PinnedMessageBaseline
    func setPinned(roomID: String, messageID: String, isPinned: Bool, expectedRoomSequence:UInt64) async throws -> ConversationCapabilityOutcome
}

enum MessageForwardingOutcome: Equatable, Sendable {
    case completed(succeeded: Int, failed: Int)
    case queued
    case rejected(code: String)
}

/// 面向界面的消息转发边界。
///
/// 界面为每条来源提交房间、消息与修订引用；真正的重试记录保存在发件箱中，
/// 因此离开选择目标页面也不会丢失转发工作。
protocol MessageForwarding: Sendable {
    func forward(sources: [ForwardMessageReference], targetRoomIDs: [String]) async throws -> MessageForwardingOutcome
}

protocol GroupAnnouncementManaging: Sendable {
    func setAnnouncement(roomID: String, body: String, expectedRevision: UInt64) async throws -> ConversationCapabilityOutcome
}

protocol GroupMemberRoleChanging: Sendable {
    func setRole(roomID: String, userID: String, role: RoomMembershipRole, expectedMembershipRevision: UInt64) async throws -> ConversationCapabilityOutcome
}

protocol GroupRolePolicyChanging: Sendable {
    func setPolicy(roomID: String, role: RoomMembershipRole, permissions: Set<GroupPermission>, expectedRevision: UInt64) async throws -> ConversationCapabilityOutcome
}

/// 为当前登录用户与目标用户打开确定性私聊房间的边界。
///
/// 请求先持久化；尚未取得原操作的成功回执时返回待处理状态。
protocol DirectConversationOpening: Sendable {
    func openConversation(with publicIdentity: PublicIdentity) async throws -> String
}

/// 在实时协议收到不透明用户标识之前先解析显式公开账号名的能力。
///
/// 这样可以让 UUID 不出现在任何面向产品的输入字段中。
protocol ConversationPublicIdentityResolving: Sendable {
    func resolve(handle: String) async throws -> PublicIdentity
}

extension HTTPPublicIdentityDirectory: ConversationPublicIdentityResolving {}
extension ContactService: ConversationPublicIdentityResolving {}

enum GroupConversationCreationOutcome: Equatable, Sendable {
    case created(roomID: String)
    /// 操作已持久化保存但尚未完成。
    ///
    /// 界面会保留该标识，使用户显式取消时能够命中同一条持久化记录。
    case queuedForRetry(operationID: String)
    case rejected(code: String)
}

enum GroupConversationCancellationOutcome: Equatable, Sendable {
    case cancelled
    case queuedForRetry
    case finalizationAlreadyStarted
}

/// 界面重建后从本地发件箱恢复的建群状态。
///
/// 它只暴露产品层状态，不暴露传输或数据库细节。
enum RestoredGroupConversationCreationStatus: Equatable, Sendable {
    case needsConfirmation(operationID:String)
    case expired
    case created(roomID:String)
    case queuedForRetry(operationID: String)
    case cancelling(operationID: String)
    case finalizing(operationID: String)
    case cancelled
    case rejected(code: String)
}

protocol GroupConversationCreating: Sendable {
    func createConversation(title: String, initialMemberUserIDs: [String]) async throws -> GroupConversationCreationOutcome
    func cancelConversationCreation(operationID: String) async throws -> GroupConversationCancellationOutcome
    func restoredCreationStatus() async throws -> RestoredGroupConversationCreationStatus?
}

struct GroupMemberItem: Equatable, Identifiable, Sendable {
    /// 目录只提供命令目标；名称与头像通过当前房间展示许可获取。
    let id: String
    let role: String

    init(id: String, role: String) {
        self.id = id
        self.role = role
    }
}

struct GroupMemberPage: Equatable, Sendable {
    let membershipRevision: UInt64
    let actorRole: String
    let members: [GroupMemberItem]
    let nextCursor: String?
}

protocol GroupMemberDirectoryReading: Sendable {
    func members(in roomID: String, cursor: String?) async throws -> GroupMemberPage
}

enum GroupMembershipChangeOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

protocol GroupMembershipChanging: Sendable {
    func membershipConfirmation(roomID:String,action:RoomMembershipAction,expectedMembershipRevision:UInt64) throws -> MembershipConfirmationWindow
    func changeMembership(targetUserID:String,confirmation:MembershipConfirmationWindow) async throws -> GroupMembershipChangeOutcome
}

enum StrangerMessagePreferenceUpdateOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

protocol StrangerMessagePreferenceUpdating: Sendable {
    func update(allowsStrangerMessages: Bool) async throws -> StrangerMessagePreferenceUpdateOutcome
}

enum UserAddPreferenceUpdateOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

protocol UserAddPreferenceUpdating: Sendable {
    func update(allowsBeingAdded: Bool) async throws -> UserAddPreferenceUpdateOutcome
}

enum ReadReceiptPreferenceUpdateOutcome: Equatable, Sendable { case accepted, queuedForRetry, rejected(code: String) }
protocol ReadReceiptPreferenceUpdating: Sendable {
    func update(allowsDirectReadReceipts: Bool, allowsGroupReadReceipts: Bool) async throws -> ReadReceiptPreferenceUpdateOutcome
}

enum UserBlockChangeOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

/// 面向界面的用户拉黑名单边界。
///
/// 命令在传输之前先持久化；收到的社交投影仍是权威来源。
protocol UserBlockChanging: Sendable {
    func changeBlock(targetUserID: String, action: UserBlockAction) async throws -> UserBlockChangeOutcome
}

enum RelationshipChangeOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

/// 面向界面的好友关系变更边界。
///
/// 可见关系状态仍由同步投影驱动；该边界只负责保存并尝试执行用户的持久化意图。
protocol RelationshipChanging: Sendable {
    func changeRelationship(targetUserID: String, action: RelationshipAction) async throws -> RelationshipChangeOutcome
}

enum GroupModerationOutcome: Equatable, Sendable {
    case accepted
    case queuedForRetry
    case rejected(code: String)
}

/// 面向界面的群成员禁言边界。
///
/// 两类审核动作都有各自独立的持久化操作与审计记录，
/// 绝不能借用普通成员变更路径来执行。
protocol MemberAdministrationManaging:Sendable {
    func administrationUpdates(roomID:RoomID) async -> AsyncThrowingStream<[MemberAdministrationPending],any Error>
    func resumeAdministration(id:UUID) async throws
    func reconfirmAdministration(id:UUID,revision:UInt64) async throws
    func discardAdministration(id:UUID) async throws
}

protocol GroupMemberMuting: Sendable {
    func muteMember(roomID: String, targetUserID: String, muteUntil: Date, reasonCode: ModerationReasonCode, expectedMembershipRevision: UInt64) async throws -> GroupModerationOutcome
}

protocol ModeratedGroupMemberRemoving: Sendable {
    func removeMemberByModerator(roomID: String, targetUserID: String, reasonCode: ModerationReasonCode, expectedMembershipRevision: UInt64) async throws -> GroupModerationOutcome
}

/// 面向界面的消息发送实现。
///
/// 它在尝试传输之前先持久化命令，因此前台连接失败会转化为持久化重试，
/// 而不是丢失界面意图。
actor OperationConversationSender: ConversationSending, ConversationSendTracking {
    private let enqueue: @Sendable (RoomID, String, [MentionTarget], [MessageEntity], MessageReplyReference?) async throws -> UUID
    private let confirmations: @Sendable (UUID) async -> AsyncThrowingStream<OperationExecutionState?, any Error>
    // Compatibility construction for existing tests/hosts; production injects the account-owned service.
    init(service: MessageSendOperationService) {
        enqueue = { try await service.enqueueMessage(roomID: $0, text: $1, mentions: $2, entities: $3, replyTo: $4) }
        confirmations = { await service.confirmationUpdates(intentID: $0) }
    }
    init(service: MessageService) {
        enqueue = { try await service.send(in: $0, text: $1, mentions: $2, entities: $3, replyTo: $4) }
        confirmations = { await service.sendConfirmations($0) }
    }
    func enqueueTracked(text: String, mentions: [MentionTarget], entities: [MessageEntity], replyTo: MessageReplyReference?, roomID: String) async throws -> UUID {
        try await enqueue(.init(roomID), text, mentions, entities, replyTo)
    }
    func sendConfirmations(intentID: UUID) async -> AsyncThrowingStream<OperationExecutionState?, any Error> {
        await confirmations(intentID)
    }
    func send(text:String,media:[MediaReference],in roomID:String) async throws -> ConversationSendOutcome {
        try await send(text:text,media:media,mentions:[],entities:[],replyTo:nil,in:roomID)
    }
    func send(text:String,media:[MediaReference],mentions:[MentionTarget],in roomID:String) async throws -> ConversationSendOutcome {
        try await send(text:text,media:media,mentions:mentions,entities:[],replyTo:nil,in:roomID)
    }
    func send(text:String,media:[MediaReference],mentions:[MentionTarget],entities:[MessageEntity],replyTo:MessageReplyReference?,in roomID:String) async throws -> ConversationSendOutcome {
        try Task.checkCancellation()
        // Attachment sends enter via durable consumer intents with explicit Ready dependencies.
        guard media.isEmpty else { throw OperationWorkError.dependencyUnavailable }
        _ = try await enqueue(.init(roomID), text, mentions, entities, replyTo)
        return .queuedForRetry
    }
}

/// 在首次网络尝试之前持久化撤回。
///
/// 界面最终展示的墓碑状态以已同步的消息投影为权威，而不是以本次确认为准。
actor OperationMessageWithdrawer: MessageWithdrawing {
    private let enqueue: @Sendable (RoomID, MessageID, UInt64) async throws -> UUID
    init(service: MessageMutationOperationService) {
        enqueue = { try await service.enqueueWithdrawal(roomID: $0, messageID: $1, expectedRevision: $2) }
    }
    init(service: MessageService) {
        enqueue = { try await service.withdraw(in: $0, messageID: $1, expectedRevision: $2) }
    }
    func withdraw(messageID:String,in roomID:String,expectedMessageRevision:UInt64) async throws -> MessageWithdrawalOutcome {
        try Task.checkCancellation()
        _ = try await enqueue(.init(roomID), .init(messageID), expectedMessageRevision)
        return .queuedForRetry
    }
}

actor OperationMessageEditor: MessageEditing, MessageMutationManaging {
    private let enqueue: @Sendable (RoomID, MessageID, UInt64, String) async throws -> UUID
    private let updates: @Sendable (RoomID) async -> AsyncThrowingStream<[MessageMutationSnapshot], any Error>
    private let retry: @Sendable (UUID) async throws -> Void
    init(service: MessageMutationOperationService) {
        enqueue = { try await service.enqueueEdit(roomID: $0, messageID: $1, expectedRevision: $2, text: $3) }
        updates = { await service.updates(roomID: $0) }; retry = { try await service.resumeConfirmation(workID: $0) }
    }
    init(service: MessageService) {
        enqueue = { try await service.edit(in: $0, messageID: $1, expectedRevision: $2, text: $3) }
        updates = { await service.mutationUpdates(in: $0) }; retry = { try await service.retryMutation($0) }
    }
    func mutationUpdates(roomID: String) async throws -> AsyncThrowingStream<[MessageMutationSnapshot], any Error> { await updates(try .init(roomID)) }
    func resumeMutationConfirmation(workID: UUID) async throws { try await retry(workID) }
    func edit(messageID: String, in roomID: String, expectedMessageRevision: UInt64, text: String) async throws -> MessageEditOutcome {
        try Task.checkCancellation()
        _ = try await enqueue(.init(roomID), .init(messageID), expectedMessageRevision, text)
        return .queuedForRetry
    }
}

/// 面向界面的已读回执上报实现。
///
/// 底层存储会原子地抑制相等或更旧的水位，因此每当本地会话变为可见时都可以调用该 actor，
/// 包括离线重启之后，也不会产生重复记录。
actor OperationConversationReadReporter: ConversationReadSyncManaging {
    private let updates: @Sendable (RoomID) async -> AsyncThrowingStream<ReadReceiptTrackingSnapshot, any Error>
    private let resume: @Sendable (RoomID) async throws -> Void
    private let archive: @Sendable (UUID) async throws -> Void
    private let restore: @Sendable (UUID) async throws -> Void
    private let record: @Sendable (RoomID, UInt64) async throws -> Bool
    init(service: ReadReceiptService) {
        updates = { await service.updates(in: $0) }; resume = { try await service.resumeConfirmation(in: $0) }
        archive = { try await service.archiveUnavailable($0) }; restore = { try await service.restoreArchive($0) }
        record = { try await service.recordReadThrough(in: $0, roomSequence: $1) }
    }
    init(service: ReadReceiptOperationService) {
        updates = { await service.statusUpdates(roomID: $0) }; resume = { try await service.resumeConfirmation(roomID: $0) }
        archive = { try await service.archiveUnavailable(workID: $0) }; restore = { try await service.restoreArchive(workID: $0) }
        record = { try await service.enqueue(roomID: $0, readThrough: $1) }
    }
    func readSyncUpdates(roomID: String) async throws -> AsyncThrowingStream<ReadReceiptTrackingSnapshot, any Error> { await updates(try .init(roomID)) }
    func resumeReadConfirmation(roomID: String) async throws { try await resume(.init(roomID)) }
    func archiveUnavailableRead(workID: UUID) async throws { try await archive(workID) }
    func restoreReadArchive(workID: UUID) async throws { try await restore(workID) }
    func recordReadThrough(roomID: String, roomSequence: UInt64) async throws -> ReadReceiptReportOutcome {
        try Task.checkCancellation()
        return try await record(.init(roomID), roomSequence) ? .queuedForRetry : .alreadyRecorded
    }
}

actor OutboxConversationStateChanger: ConversationStateChanging, PersonalPreferenceManaging {
    private let service: PersonalPreferenceService
    init(service: PersonalPreferenceService) { self.service = service }
    func preferenceUpdates(limit: Int) async -> AsyncThrowingStream<[PersonalPreferencePending], any Error> { await service.pendingUpdates(limit: limit) }
    func desiredPreferenceTarget(_ fallback: PersonalPreferenceTarget) async throws -> PersonalPreferenceTarget { try await service.desiredTarget(fallback: fallback) }
    func resumePreference(_ id: UUID) async throws { try await service.resumeConfirmation(intentID: id) }
    func discardPreference(_ id: UUID) async throws { try await service.discard(intentID: id) }

    func setState(roomID: String, isPinned: Bool, isArchived: Bool, muteUntil: Date?) async throws -> ConversationCapabilityOutcome {
        try Task.checkCancellation()
        try await service.enqueue(.conversation(roomID: .init(roomID), isPinned: isPinned, isArchived: isArchived, muteUntil: muteUntil))
        return .queuedForRetry
    }
}

protocol GroupCapabilityManaging:Sendable {
    var service:GroupCapabilityService { get }
}

struct OperationGroupMessagePinner: GroupMessagePinning, GroupCapabilityManaging {
    let service:GroupCapabilityService
    init(service: GroupCapabilityService) { self.service = service }
    init(service: GroupCapabilityOperationService) { self.service = .init(service: service) }
    func pinBaseline(roomID:String,messageID:String) async throws -> PinnedMessageBaseline {
        try await service.pinBaseline(roomID:.init(roomID),messageID:.init(messageID))
    }
    func setPinned(roomID:String,messageID:String,isPinned:Bool,expectedRoomSequence:UInt64) async throws -> ConversationCapabilityOutcome {
        let confirmation=try service.confirmationWindow(roomID:.init(roomID),action:.pin(messageID:.init(messageID),isPinned:isPinned,expectedRoomSequence:expectedRoomSequence))
        try await service.enqueue(confirmation:confirmation)
        return .queuedForRetry
    }
}

protocol ForwardPlanManaging: MessageForwarding {
    func updates(sourceRoomID:RoomID) async -> AsyncThrowingStream<[ForwardPlanSnapshot],any Error>
    func resumeConfirmation(workID:UUID) async throws
    func cancelRemaining(workID:UUID) async throws
}
actor OperationMessageForwarder: ForwardPlanManaging {
    private let enqueue: @Sendable ([ForwardMessageReference], [RoomID]) async throws -> UUID
    private let observe: @Sendable (RoomID) async -> AsyncThrowingStream<[ForwardPlanSnapshot], any Error>
    private let retry: @Sendable (UUID) async throws -> Void
    private let cancel: @Sendable (UUID) async throws -> Void
    init(service: ForwardPlanOperationService) {
        enqueue = { try await service.enqueue(sources: $0, targetRoomIDs: $1) }; observe = { await service.updates(sourceRoomID: $0) }
        retry = { try await service.resumeConfirmation(workID: $0) }; cancel = { try await service.cancelRemaining(workID: $0) }
    }
    init(service: MessageService) {
        enqueue = { try await service.forward(sources: $0, to: $1) }; observe = { await service.forwardUpdates(in: $0) }
        retry = { try await service.retryForward($0) }; cancel = { try await service.cancelForward($0) }
    }
    func forward(sources: [ForwardMessageReference], targetRoomIDs: [String]) async throws -> MessageForwardingOutcome {
        _ = try await enqueue(sources, targetRoomIDs.map(RoomID.init)); return .queued
    }
    func updates(sourceRoomID: RoomID) async -> AsyncThrowingStream<[ForwardPlanSnapshot], any Error> { await observe(sourceRoomID) }
    func resumeConfirmation(workID: UUID) async throws { try await retry(workID) }
    func cancelRemaining(workID: UUID) async throws { try await cancel(workID) }
}

struct OperationGroupAnnouncementManager: GroupAnnouncementManaging {
    let service:GroupCapabilityService
    init(service: GroupCapabilityService) { self.service = service }
    init(service: GroupCapabilityOperationService) { self.service = .init(service: service) }
    func setAnnouncement(roomID:String,body:String,expectedRevision:UInt64) async throws -> ConversationCapabilityOutcome {
        let confirmation=try service.confirmationWindow(roomID:.init(roomID),action:.announcement(body:body,expectedRevision:expectedRevision))
        try await service.enqueue(confirmation:confirmation)
        return .queuedForRetry
    }
}

struct OperationGroupMemberRoleChanger: GroupMemberRoleChanging {
    let service:GroupCapabilityService
    init(service: GroupCapabilityService) { self.service = service }
    init(service: GroupCapabilityOperationService) { self.service = .init(service: service) }
    func setRole(roomID:String,userID:String,role:RoomMembershipRole,expectedMembershipRevision:UInt64) async throws -> ConversationCapabilityOutcome {
        let confirmation=try service.confirmationWindow(roomID:.init(roomID),action:.memberRole(targetUserID:.init(userID),role:role,expectedMembershipRevision:expectedMembershipRevision))
        try await service.enqueue(confirmation:confirmation)
        return .queuedForRetry
    }
}

struct OperationGroupRolePolicyChanger: GroupRolePolicyChanging {
    let service:GroupCapabilityService
    init(service: GroupCapabilityService) { self.service = service }
    init(service: GroupCapabilityOperationService) { self.service = .init(service: service) }
    func setPolicy(roomID:String,role:RoomMembershipRole,permissions:Set<GroupPermission>,expectedRevision:UInt64) async throws -> ConversationCapabilityOutcome {
        let confirmation=try service.confirmationWindow(roomID:.init(roomID),action:.rolePermissions(role:role,permissions:permissions,expectedRevision:expectedRevision))
        try await service.enqueue(confirmation:confirmation)
        return .queuedForRetry
    }
}

enum DirectConversationOpeningState:Error {
    case queued(UUID)
    case rejected
    case expired
}

protocol DirectConversationRecovering:DirectConversationOpening {
    var service:DirectConversationService { get }
}

struct OperationDirectConversationOpener: DirectConversationRecovering {
    let service: DirectConversationService
    init(service: DirectConversationService, confirmationTimeout: Duration = .seconds(20)) { self.service = service; self.confirmationTimeout = confirmationTimeout }
    init(service: DirectRoomOperationService, confirmationTimeout: Duration = .seconds(20)) { self.service = .init(service: service); self.confirmationTimeout = confirmationTimeout }
    var confirmationTimeout: Duration = .seconds(20)

    func openConversation(with publicIdentity: PublicIdentity) async throws -> String {
        let id = try await service.enqueue(publicIdentity: publicIdentity)
        try Task.checkCancellation()
        if let receipt = try await service.receipt(id: id) { return try roomID(from: receipt) }
        try await service.resumeIfNeeded(id: id)
        do {
            return try await HTTPRequestDeadline.run(until: .now.advanced(by: confirmationTimeout), service: "directConversation") {
                // The observation's first snapshot also covers a receipt committed
                // between enqueue and subscribing. Never consume another work ID.
                for try await requests in await service.updates() {
                    try Task.checkCancellation()
                    guard let request = requests.first(where: { $0.work.id == id }) else { continue }
                    if let receipt = request.receipt { return try roomID(from: receipt) }
                    if request.work.execution == .expiredUnsubmitted || request.work.execution == .cancelledLocally {
                        throw DirectConversationOpeningState.expired
                    }
                    if request.work.scheduling == .needsAttention { throw DirectConversationOpeningState.queued(id) }
                }
                try Task.checkCancellation()
                throw DirectConversationOpeningState.queued(id)
            }
        } catch let failure as HTTPFailure where failure.kind == .deadlineExceeded {
            // Stop the UI waiter, retaining the original durable request for retry.
            throw DirectConversationOpeningState.queued(id)
        }
    }

    private func roomID(from receipt: DirectRoomOperationReceipt) throws -> String {
        switch receipt.outcome {
        case .opened(let roomID, _): return roomID.rawValue
        case .closed, .rejected(.firstSubmissionExpired): throw DirectConversationOpeningState.expired
        case .rejected: throw DirectConversationOpeningState.rejected
        }
    }
}

/// 持久化建群的界面边界。
///
/// 请求先写入本地，再由账户执行器推进有界步骤。
protocol GroupCreationRecovering:GroupConversationCreating {
    func creationUpdates() async -> AsyncThrowingStream<Void,any Error>
    func resumeCreation(operationID:String) async throws
}
struct OperationGroupConversationCreator:GroupCreationRecovering {
    let service:GroupCreationService
    init(service: GroupCreationService) { self.service = service }
    init(service: GroupCreationOperationService) { self.service = .init(service: service) }
    func creationUpdates() async -> AsyncThrowingStream<Void,any Error> { await service.updates() }
    func createConversation(title:String,initialMemberUserIDs:[String]) async throws -> GroupConversationCreationOutcome {
        let members=try initialMemberUserIDs.map { try UserID($0.trimmingCharacters(in:.whitespacesAndNewlines)) }
        let id=try await service.enqueue(title:title,members:members)
        return .queuedForRetry(operationID:id.uuidString)
    }
    func cancelConversationCreation(operationID:String) async throws -> GroupConversationCancellationOutcome {
        guard let id=UUID(uuidString:operationID) else { throw OperationWorkError.invalidRecord }
        try await service.requestCancellation(id:id)
        let pending=try await service.pending(id:id)
        return pending.progress?.phase == .finalizing ? .finalizationAlreadyStarted:.queuedForRetry
    }
    func resumeCreation(operationID:String) async throws {
        guard let id=UUID(uuidString:operationID) else { throw OperationWorkError.invalidRecord }
        try await service.resume(id:id)
    }
    func restoredCreationStatus() async throws -> RestoredGroupConversationCreationStatus? {
        guard let pending=try await service.latest() else { return nil }
        let id=pending.work.id.uuidString
        if let receipt=pending.receipt {
            switch receipt.outcome {
            case .created(let room,_,_,_): return .created(roomID:room.rawValue)
            case .closed:return pending.cancellationRequested ? .cancelled:.expired
            case .rejected(.submissionExpired):return .expired
            case .rejected(let reason):return .rejected(code:reason.rawValue)
            }
        }
        if pending.work.execution == .expiredUnsubmitted { return .expired }
        if pending.work.execution == .cancelledLocally { return .cancelled }
        if pending.work.scheduling == .needsAttention { return .needsConfirmation(operationID:id) }
        if pending.progress?.phase == .finalizing { return .finalizing(operationID:id) }
        if pending.cancellationRequested { return .cancelling(operationID:id) }
        return .queuedForRetry(operationID:id)
    }
}

actor RealtimeGroupMemberDirectory: GroupMemberDirectoryReading {
    private let transport: any ClientMembershipDirectoryTransport

    init(transport: any ClientMembershipDirectoryTransport) { self.transport = transport }

    func members(in roomID: String, cursor: String?) async throws -> GroupMemberPage {
        let page = try await transport.listRoomMembers(roomID: .init(roomID), cursor: cursor, pageSize: 100)
        return .init(
            membershipRevision: page.membershipRevision,
            actorRole: Self.displayRole(page.actorRole),
            members: page.members.map {
                .init(
                    id: $0.userID.rawValue,
                    role: Self.displayRole($0.role)
                )
            },
            nextCursor: page.nextCursor
        )
    }

    private static func displayRole(_ role: RoomMembershipRole) -> String {
        switch role {
        case .owner: "群主"
        case .admin: "管理员"
        case .member: "成员"
        }
    }
}

actor RealtimeGroupReadReceiptReader: GroupReadReceiptReading {
    private let query: @Sendable (RoomID, MessageID, String?) async throws -> ReadReceiptReadersPage
    init(service: ReadReceiptService) { query = { try await service.readers(in: $0, messageID: $1, cursor: $2) } }
    init(transport: any ClientReadReceiptTransport) {
        query = { try await transport.listReadReceiptReaders(roomID: $0, messageID: $1, cursor: $2, pageSize: 50) }
    }
    func readers(roomID: String, messageID: String, cursor: String?) async throws -> ReadReceiptReadersPage {
        try await query(.init(roomID), .init(messageID), cursor)
    }
}

actor OperationLiveActivityPreferenceUpdater:LiveActivityPreferenceUpdating,LiveActivityPreferenceReading {
    let service:AccountPreferenceService
    init(service:AccountPreferenceService) { self.service=service }
    func update(allowsOnlinePresence:Bool,allowsTypingIndicators:Bool) async throws -> LiveActivityPreferenceUpdateOutcome {
        _ = try await service.enqueue(value:.liveActivity(allowsOnlinePresence:allowsOnlinePresence,allowsTypingIndicators:allowsTypingIndicators));return .queuedForRetry
    }
    func preferences() async throws -> LiveActivityPreferences {
        let snapshot:AccountPreferenceSnapshot
        if let cached=try await service.cachedBaseline(kind:.liveActivityPreference) {snapshot=cached} else {return .init(allowsOnlinePresence:true,allowsTypingIndicators:true,updatedAt:Date())}
        guard case .liveActivity(let online,let typing)=snapshot.value else { throw AccountPreferenceValidationError.invalidSnapshot }
        return .init(allowsOnlinePresence:online,allowsTypingIndicators:typing,updatedAt:Date())
    }
}

actor RealtimeConversationLiveActivity: ConversationLiveActivityManaging {
    private let transport: any ClientLiveActivityTransport
    private let events: any LiveActivityEventSource
    private let localStore:GRDBLocalSyncStore

    init(transport: any ClientLiveActivityTransport, events: any LiveActivityEventSource,localStore:GRDBLocalSyncStore) {
        self.transport = transport; self.events = events;self.localStore=localStore
    }

    func activate(roomID: String, includesPresence: Bool) async throws -> PresenceState? {
        let room = try RoomID(roomID)
        try await transport.subscribeTyping(roomID: room)
        return includesPresence ? try await transport.subscribePresence(roomID: room) : nil
    }

    func deactivate(roomID: String, includesPresence: Bool) async {
        guard let room = try? RoomID(roomID) else { return }
        try? await transport.setTyping(roomID: room, isTyping: false)
        try? await transport.unsubscribeTyping(roomID: room)
        if includesPresence { try? await transport.unsubscribePresence(roomID: room) }
    }

    func setTyping(roomID: String, isTyping: Bool) async throws {
        let permitted:Bool
        if isTyping { permitted=try await localStore.allowsLocalTypingPublication() } else { permitted=true }
        try await transport.setTyping(roomID: .init(roomID), isTyping: isTyping && permitted)
    }
    func nextEvent() async throws -> LiveActivityEvent { try await events.nextLiveActivityEvent() }
}

/// 面向界面的群成员变更实现。
///
/// 它在尝试实时请求之前记录成员操作；授权权威仍在服务端，
/// 界面只是不再展示已知对当前成员角色无效的控件。
protocol MembershipManaging:Sendable {
    func membershipUpdates(roomID:RoomID) async -> AsyncThrowingStream<[MembershipPending],any Error>
    func resumeMembership(id:UUID) async throws
    func reconfirmMembership(id:UUID,confirmation:MembershipConfirmationWindow) async throws
    func discardMembership(id:UUID) async throws
}
actor OperationGroupMembershipChanger:GroupMembershipChanging,MembershipManaging {
    let service:GroupMembershipService
    init(service:GroupMembershipService) { self.service=service }
    init(service:MembershipOperationService) { self.service = .init(service: service) }
    nonisolated func membershipConfirmation(roomID:String,action:RoomMembershipAction,expectedMembershipRevision:UInt64) throws -> MembershipConfirmationWindow {
        try service.confirmationWindow(roomID:.init(roomID),action:action,expectedMembershipRevision:expectedMembershipRevision)
    }
    func changeMembership(targetUserID:String,confirmation:MembershipConfirmationWindow) async throws -> GroupMembershipChangeOutcome {
        _ = try await service.enqueue(targetUserID:.init(targetUserID),confirmation:confirmation)
        return .queuedForRetry
    }
    func membershipUpdates(roomID:RoomID) async -> AsyncThrowingStream<[MembershipPending],any Error> { await service.updates(roomID:roomID) }
    func resumeMembership(id:UUID) async throws { try await service.resumeConfirmation(id:id) }
    func reconfirmMembership(id:UUID,confirmation:MembershipConfirmationWindow) async throws { _ = try await service.reconfirmDraft(id:id,confirmation:confirmation) }
    func discardMembership(id:UUID) async throws { try await service.discardDraft(id:id) }
}

actor OperationGroupMemberAdministrator: GroupMemberMuting, ModeratedGroupMemberRemoving, MemberAdministrationManaging {
    let service:GroupAdministrationService
    init(service:GroupAdministrationService) { self.service=service }
    init(service:MemberAdministrationOperationService) { self.service = .init(service: service) }
    func administrationUpdates(roomID:RoomID) async -> AsyncThrowingStream<[MemberAdministrationPending],any Error> { await service.updates(roomID:roomID) }
    func resumeAdministration(id:UUID) async throws { try await service.resumeConfirmation(id:id) }
    func reconfirmAdministration(id:UUID,revision:UInt64) async throws { _ = try await service.reconfirmDraft(id:id,expectedMembershipRevision:revision) }
    func discardAdministration(id:UUID) async throws { try await service.discardDraft(id:id) }
    func muteMember(roomID:String,targetUserID:String,muteUntil:Date,reasonCode:ModerationReasonCode,expectedMembershipRevision:UInt64) async throws -> GroupModerationOutcome {
        guard let until=UInt64(exactly:(muteUntil.timeIntervalSince1970*1_000).rounded(.towardZero)),until>0 else { throw MemberAdministrationValidationError.invalidIntent }
        _ = try await service.enqueue(roomID:.init(roomID),targetUserID:.init(targetUserID),action:.mute(untilMilliseconds:until),reasonCode:reasonCode,expectedMembershipRevision:expectedMembershipRevision)
        return .queuedForRetry
    }
    func removeMemberByModerator(roomID:String,targetUserID:String,reasonCode:ModerationReasonCode,expectedMembershipRevision:UInt64) async throws -> GroupModerationOutcome {
        _ = try await service.enqueue(roomID:.init(roomID),targetUserID:.init(targetUserID),action:.remove,reasonCode:reasonCode,expectedMembershipRevision:expectedMembershipRevision)
        return .queuedForRetry
    }
}

/// 面向界面的陌生人消息偏好更新实现。
///
/// 它把用户接收偏好保存在持久化社交命令发件箱中。其他设备修改该设置后，
/// 远端同步投影仍是权威；该 actor 负责在连接中断时保留本地意图。
actor OperationStrangerMessagePreferenceUpdater:StrangerMessagePreferenceUpdating {
    let service:AccountPreferenceService
    init(service:AccountPreferenceService) { self.service=service }
    func update(allowsStrangerMessages:Bool) async throws -> StrangerMessagePreferenceUpdateOutcome {
        _ = try await service.enqueue(value:.strangerMessage(allowsStrangerMessages ? .allow : .deny));return .queuedForRetry
    }
}
actor OperationUserAddPreferenceUpdater:UserAddPreferenceUpdating {
    let service:AccountPreferenceService
    init(service:AccountPreferenceService) { self.service=service }
    func update(allowsBeingAdded:Bool) async throws -> UserAddPreferenceUpdateOutcome {
        _ = try await service.enqueue(value:.userAdd(allowsBeingAdded ? .allow : .deny));return .queuedForRetry
    }
}
actor OperationReadReceiptPreferenceUpdater:ReadReceiptPreferenceUpdating {
    let service:AccountPreferenceService
    init(service:AccountPreferenceService) { self.service=service }
    func update(allowsDirectReadReceipts:Bool,allowsGroupReadReceipts:Bool) async throws -> ReadReceiptPreferenceUpdateOutcome {
        _ = try await service.enqueue(value:.readReceipt(allowsDirectReadReceipts:allowsDirectReadReceipts,allowsGroupReadReceipts:allowsGroupReadReceipts));return .queuedForRetry
    }
}

protocol SocialOperationManaging:Sendable {
    func socialProposals() async -> AsyncThrowingStream<[SocialOperationProposal],any Error>
    func saveSocialProposal(action:SocialOperationAction,target:UserID) async throws -> UUID
    func confirmSocialProposal(id:UUID,snapshot:SocialOperationSnapshot) async throws
    func discardSocialProposal(id:UUID) async throws
    func socialBaseline(target:UserID) async throws -> SocialOperationSnapshot
    func enqueueSocial(action:SocialOperationAction,snapshot:SocialOperationSnapshot) async throws
    func socialUpdates() async -> AsyncThrowingStream<[SocialOperationPending],any Error>
    func resumeSocialConfirmation(workID:UUID) async throws
}
actor OperationUserBlockChanger:UserBlockChanging,SocialOperationManaging {
    let service:RelationshipService
    init(service:RelationshipService) { self.service=service }
    init(service:SocialOperationService) { self.service = .init(service: service) }
    func changeBlock(targetUserID:String,action:UserBlockAction) async throws -> UserBlockChangeOutcome {
        _ = try await service.enqueue(action:.userBlock(action),targetUserID:.init(targetUserID));return .queuedForRetry
    }
    func socialProposals() async -> AsyncThrowingStream<[SocialOperationProposal],any Error> { await service.proposalUpdates() }
    func saveSocialProposal(action:SocialOperationAction,target:UserID) async throws -> UUID { try await service.saveProposal(action:action,target:target) }
    func confirmSocialProposal(id:UUID,snapshot:SocialOperationSnapshot) async throws { try await service.confirmProposal(id:id,snapshot:snapshot) }
    func discardSocialProposal(id:UUID) async throws { try await service.discardProposal(id:id) }
    func socialBaseline(target:UserID) async throws -> SocialOperationSnapshot { try await service.baseline(targetUserID:target) }
    func enqueueSocial(action:SocialOperationAction,snapshot:SocialOperationSnapshot) async throws { _ = try await service.enqueue(action:action,snapshot:snapshot) }
    func socialUpdates() async -> AsyncThrowingStream<[SocialOperationPending],any Error> { await service.updates() }
    func resumeSocialConfirmation(workID:UUID) async throws { try await service.resumeConfirmation(workID:workID) }
}
actor OperationRelationshipChanger:RelationshipChanging,SocialOperationManaging {
    let service:RelationshipService
    init(service:RelationshipService) { self.service=service }
    init(service:SocialOperationService) { self.service = .init(service: service) }
    func changeRelationship(targetUserID:String,action:RelationshipAction) async throws -> RelationshipChangeOutcome {
        _ = try await service.enqueue(action:.relationship(action),targetUserID:.init(targetUserID));return .queuedForRetry
    }
    func socialProposals() async -> AsyncThrowingStream<[SocialOperationProposal],any Error> { await service.proposalUpdates() }
    func saveSocialProposal(action:SocialOperationAction,target:UserID) async throws -> UUID { try await service.saveProposal(action:action,target:target) }
    func confirmSocialProposal(id:UUID,snapshot:SocialOperationSnapshot) async throws { try await service.confirmProposal(id:id,snapshot:snapshot) }
    func discardSocialProposal(id:UUID) async throws { try await service.discardProposal(id:id) }
    func socialBaseline(target:UserID) async throws -> SocialOperationSnapshot { try await service.baseline(targetUserID:target) }
    func enqueueSocial(action:SocialOperationAction,snapshot:SocialOperationSnapshot) async throws { _ = try await service.enqueue(action:action,snapshot:snapshot) }
    func socialUpdates() async -> AsyncThrowingStream<[SocialOperationPending],any Error> { await service.updates() }
    func resumeSocialConfirmation(workID:UUID) async throws { try await service.resumeConfirmation(workID:workID) }
}

/// 把活跃会话界面桥接到可复用房间日志引擎的适配器。
///
/// 它使 SwiftUI 存储无需直接访问 SQLite 或实现实时协议。
/// 混合大群持久化房间日志游标；标准群只使用独立的内存前台预览游标，
/// 其持久化投递权威仍是常规扇出。
actor RealtimeActiveHybridGroupSynchronizer: ActiveHybridGroupSynchronizing {
    private let groupEventSync: GroupEventSyncEngine
    private let localStore: GRDBLocalSyncStore
    private let subscriptionTransport: any ClientGroupEventSubscriptionTransport
    private let wakeSource: any GroupEventAvailabilityHintSource

    init(
        groupEventSync: GroupEventSyncEngine,
        localStore: GRDBLocalSyncStore,
        subscriptionTransport: any ClientGroupEventSubscriptionTransport,
        wakeSource: any GroupEventAvailabilityHintSource
    ) {
        self.groupEventSync = groupEventSync
        self.localStore = localStore
        self.subscriptionTransport = subscriptionTransport
        self.wakeSource = wakeSource
    }

    func synchronizeOnePage(roomID: String) async throws -> ActiveHybridGroupSyncOutcome {
        let parsedRoomID = try RoomID(roomID)
        guard let access = try await localStore.groupEventAccess(roomID: parsedRoomID),
              access.isAuthorized
        else {
            return .notHybridRoom
        }
        let progress: GroupEventSyncProgress
        do {
            progress = try await groupEventSync.synchronizeOnePage(roomID: parsedRoomID)
        } catch let error as RealtimeTransportError {
            guard case .server(let code, _, _, _) = error, code == "FORBIDDEN" else { throw error }
            try await localStore.markRoomEventUnauthorized(roomID: parsedRoomID)
            return .notHybridRoom
        }
        return .synchronized(appliedEventCount: progress.appliedEventCount, hasMore: progress.hasMore)
    }

    func subscribe(roomID: String) async throws -> ActiveHybridGroupSubscriptionOutcome {
        let parsedRoomID = try RoomID(roomID)
        guard let access = try await localStore.groupEventAccess(roomID: parsedRoomID),
              access.isAuthorized
        else {
            return .notHybridRoom
        }
        do {
            let cursor = try await localStore.groupEventCursor(roomID: parsedRoomID)
            let subscription = try await subscriptionTransport.subscribeToGroupEvents(
                roomID: parsedRoomID,
                afterRoomSequence: cursor
            )
            guard subscription.roomID == parsedRoomID else { throw RealtimeTransportError.unexpectedResponse }
            return .subscribed(highWatermark: subscription.highWatermark)
        } catch let error as RealtimeTransportError {
            guard case .server(let code, _, _, _) = error, code == "FORBIDDEN" else { throw error }
            try await localStore.markRoomEventUnauthorized(roomID: parsedRoomID)
            return .notHybridRoom
        }
    }

    func nextWake() async throws -> ActiveHybridGroupWake {
        let wake = try await wakeSource.nextGroupEventAvailabilityHint()
        return .init(
            roomID: wake.roomID.rawValue,
            highWatermark: wake.highWatermark,
            liveEvents: wake.liveEvents
        )
    }

    func applyLiveEvent(_ wake: ActiveHybridGroupWake) async throws -> Bool {
        guard let roomID = try? RoomID(wake.roomID),
              let access = try await localStore.groupEventAccess(roomID: roomID),
              access.isAuthorized
        else { return false }
        return try await groupEventSync.applyOnlineEvents(.init(roomID: roomID,
            highWatermark: wake.highWatermark, liveEvents: wake.liveEvents))
    }

    func unsubscribe(roomID: String) async {
        guard let parsedRoomID = try? RoomID(roomID) else { return }
        try? await subscriptionTransport.unsubscribeFromGroupEvents(roomID: parsedRoomID)
    }
}

/// The account owns coverage presentation; socket authentication alone does
/// not establish notification coverage. One loop owner per physical generation.
@MainActor @Observable
final class AppRealtimeCoverage {
    enum State: Equatable { case disconnected, recovering, ready }
    enum ConnectionState: Equatable { case connecting, connected, disconnected }
    private(set) var connectionState: ConnectionState = .connecting
    private(set) var syncPhase: RoomRecoveryPhase = .idle
    // Publishing a restored account precedes its first authenticated loop.
    // No connection has failed at this point.
    private(set) var state: State = .recovering
    private(set) var reason: RealtimeCoverageState.Reason? = .installing
    private(set) var scopes: [RealtimeCoverageState.Scope: RealtimeCoverageState] = [:]
    private var loopID: UUID?
    private var connectionGeneration: UUID?
    // These five bounded fences survive scope Ended. Removing a presentation
    // snapshot must not allow a late Ready to resurrect the previous scope.
    private var revisions: [RealtimeCoverageState.Scope: UInt64] = [:]
    private var generations: [RealtimeCoverageState.Scope: UInt64] = [:]
    private var endedScopes: Set<RealtimeCoverageState.Scope> = []

    func begin(_ id: UUID) {
        loopID = id; connectionGeneration = nil
        connectionState = .connected
        syncPhase = .establishingCoverage
        scopes.removeAll(); revisions.removeAll(); generations.removeAll(); endedScopes.removeAll()
        state = .recovering; reason = .installing
    }

    func updateSyncPhase(_ phase: RoomRecoveryPhase, loop: UUID) {
        guard loopID == loop else { return }
        syncPhase = phase
    }

    func receive(_ value: RealtimeCoverageState, loop: UUID, account: UserID) {
        guard loopID == loop,
              connectionGeneration == nil || connectionGeneration == value.connectionGeneration,
              value.revision > (revisions[value.scope] ?? 0),
              value.scopeGeneration >= (generations[value.scope] ?? 0),
              !(value.status != .ended && endedScopes.contains(value.scope)
                && value.scopeGeneration == generations[value.scope]) else { return }
        if value.scope == .account || value.scope == .directory {
            guard value.scopeID.lowercased() == account.rawValue.lowercased() else { return }
        }
        connectionGeneration = value.connectionGeneration
        revisions[value.scope] = value.revision; generations[value.scope] = value.scopeGeneration
        if value.status == .ended {
            scopes.removeValue(forKey: value.scope); endedScopes.insert(value.scope)
        } else {
            scopes[value.scope] = value; endedScopes.remove(value.scope)
        }
        refreshPresentation()
    }

    private func refreshPresentation() {
        guard loopID != nil else { state = .disconnected; reason = nil; return }
        guard scopes[.account] != nil else {
            state = endedScopes.contains(.account) ? .disconnected : .recovering
            reason = endedScopes.contains(.account) ? .cancelled : .installing
            return
        }
        // Report a received recovery/failure even while another required scope
        // has not arrived, rather than replacing it with "installing".
        let priority: [RealtimeCoverageState.Scope] = [.account, .room, .directory, .presence, .typing]
        if let pending = priority.compactMap({ scopes[$0] }).first(where: { $0.status != .ready }) {
            state = .recovering; reason = pending.reason
            return
        }
        // The app always installs both account and account-room directory
        // notifications. Their frames can arrive separately (or be replayed
        // separately to this observer); account Ready alone is not app Ready.
        guard scopes[.directory] != nil else {
            state = .recovering
            reason = endedScopes.contains(.directory) ? .cancelled : .installing
            return
        }
        // Optional room/presence/typing scopes only participate while active.
        // Ready concerns notification coverage, never durable cursor catch-up.
        state = .ready; reason = .confirmed
    }

    func end(_ id: UUID) {
        guard loopID == id else { return }
        loopID = nil; connectionGeneration = nil
        connectionState = .disconnected
        syncPhase = .idle
        scopes.removeAll(); revisions.removeAll(); generations.removeAll(); endedScopes.removeAll()
        state = .disconnected; reason = nil
    }
}

struct AppRealtimeRuntime {
    let accountRuntime: AccountRuntime
    let personalPreferences: PersonalPreferenceService
    let profiles: ProfileService
    let resources: ResourceService
    let nameOperations: ProfileNameService
    let resourceTransfers: ResourceTransferEngine
    let runtime: ClientRuntime
    let lastTimedOutRealtimeCommand: @Sendable () async -> FrameCommand?
    let realtimeCoverage: AppRealtimeCoverage
    let roomRecovery: RoomRecoveryRunner
    let backgroundSync: BackgroundSyncRunner
    let projectionChangeNotifier: ProjectionChangeNotifier
    let sender: any ConversationSending
    let messageWithdrawer: any MessageWithdrawing
    let messageSendOperations: MessageSendOperationService
    let messages: MessageService
    let readReceipts: ReadReceiptService
    let messageMutationOperations: MessageMutationOperationService
    let messageEditor: any MessageEditing
    let readReceiptOperations: ReadReceiptOperationService
    let readReceiptReporter: any ConversationReadReporting
    let conversationStateChanger: any ConversationStateChanging
    let favoriteSnapshots: FavoriteSnapshotService
    let groupMessagePinner: any GroupMessagePinning
    let messageModerationOperations:MessageModerationOperationService
    let contacts: ContactService
    let groups: GroupService
    let accountPreferences:AccountPreferenceService
    let forwardPlanOperations:ForwardPlanOperationService
    let messageForwarder: any MessageForwarding
    let groupAnnouncementManager: any GroupAnnouncementManaging
    let groupMemberRoleChanger: any GroupMemberRoleChanging
    let groupRolePolicyChanger: any GroupRolePolicyChanging
    let groupReadReceiptReader: any GroupReadReceiptReading
    let conversationLiveActivity: any ConversationLiveActivityManaging
    let attachmentUploader: ForegroundConversationAttachmentUploader
    let groupAvatarIntents: GroupAvatarIntentEngine
    let groupAvatarManager: GroupAvatarManagementService
    let mediaDownloader: any ConversationMediaDownloading
    let mediaDownloadResolver: HTTPMediaDownloadTargetResolver
    let mediaCacheMaintenance: ForegroundConversationMediaDownloader
    let activeHybridGroupSynchronizer: any ActiveHybridGroupSynchronizing
    let roomSubscriptions: RoomSubscriptionCoordinator
    let makeAuthorPresentationCoordinator: @Sendable (ProfilePresentationRepository) -> AuthorPresentationPageCoordinator
    let profileRepository: ProfileRepository
    let profilePresentations: ProfilePresentationRepository

    @MainActor
    init(
        configuration: AppConfiguration,
        actorUserID: UserID,
        deviceID: DeviceID,
        authSession: AuthSession,
        authEpoch: AuthSessionEpoch,
        localStore: GRDBLocalSyncStore,
        resourceCenter: ResourceCenter,
        clientSession: ClientSession? = nil,
        testRoomNotificationInterceptor: (@Sendable (String, UInt64, Int) -> Bool)? = nil,
        testRoomProgressObserver: (@Sendable (RoomID, UInt64) async throws -> Void)? = nil,
        testRoomRecoveryObserver: (@Sendable (RoomRecoveryObservation) -> Void)? = nil,
        testConnectionObserver: (@Sendable (TLSFrameConnection) -> Void)? = nil
    ) async throws {
        let coverage = AppRealtimeCoverage()
        realtimeCoverage = coverage
        let frameLimits = try FrameLimits(
            maximumPayloadBytes: 65_536,
            acceptedVersions: IMProtocolVersion.supportedVersions.union([0])
        )
        let accountRuntime = AccountRuntime()
        self.accountRuntime = accountRuntime
        let connection = TLSFrameConnection(endpoint: configuration.realtimeEndpoint, frameLimits: frameLimits,
                                              supportsAuthorPresentationDelta: true, workScheduler: accountRuntime.scheduler,
                                              testRoomNotificationInterceptor: testRoomNotificationInterceptor)
        await localStore.useCommandTimeAnchor(connection.serverTime)
        testConnectionObserver?(connection)
        lastTimedOutRealtimeCommand = { await connection.lastTimedOutCommand() }
        let transport = ProtobufSyncTransport(
            wire: connection,
            protocolVersion: UInt8(IMProtocolVersion.current),
            durableRoomProgress: { roomID in try await localStore.roomProgressAppliedSequence(roomID: roomID) },
            testRoomProgressObserver: testRoomProgressObserver
        )
        let accountHTTP = SessionHTTPAuthorization(session: authSession, epoch: authEpoch,
            transport: try RegisteredAccountHTTPTransport(executor: accountRuntime.httpExecutor,
                allowedBases: [configuration.accountBaseURL, configuration.mediaEdgeEndpoint.deletingLastPathComponent().deletingLastPathComponent()],
                scope: accountRuntime.queryScope(accountID: actorUserID.rawValue, authorizationDomain: "accountHTTP")), scheduler: accountRuntime.scheduler)
        let messageClient = RoutedMessageSendOperationClient(accountID: actorUserID,
            realtime: ProtobufMessageSendOperationClient(transport: transport, connection: connection))
        let messageSendOperations=MessageSendOperationService(accountID:actorUserID,store:localStore,client:messageClient)
        self.messageSendOperations=messageSendOperations
        let socialOperations=SocialOperationService(accountID:actorUserID,store:localStore,
            client:try HTTPSocialOperationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        let accountPreferences=AccountPreferenceService(accountID:actorUserID,activationID:accountRuntime.ownerID,store:localStore,
            client:try HTTPAccountPreferenceOperationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP),
            commandNow: { try connection.serverTime.now() })
        self.accountPreferences=accountPreferences
        let groupCreationOperations=GroupCreationOperationService(accountID:actorUserID,store:localStore,
            client:try HTTPGroupCreationOperationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        self.messageModerationOperations=MessageModerationOperationService(accountID:actorUserID,activationID:accountRuntime.ownerID,store:localStore,
            client:try HTTPMessageModerationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        let directRoomOperations=DirectRoomOperationService(accountID:actorUserID,store:localStore,
            client:try HTTPDirectRoomOperationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        let membershipOperations=MembershipOperationService(accountID:actorUserID,activationID:accountRuntime.ownerID,store:localStore,
            client:try HTTPMembershipOperationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        let memberAdministrationOperations=MemberAdministrationOperationService(accountID:actorUserID,activationID:accountRuntime.ownerID,store:localStore,
            client:try HTTPMemberAdministrationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        let messageMutationOperations=MessageMutationOperationService(accountID:actorUserID,store:localStore,
            client:try HTTPMessageMutationOperationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        self.messageMutationOperations=messageMutationOperations
        let readReceiptOperations = ReadReceiptOperationService(accountID:actorUserID,store:localStore,
            client:try ReadReceiptOperationAdapter(realtime:transport,baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        self.readReceiptOperations = readReceiptOperations
        let readReceipts: ReadReceiptService
        if let clientSession {
            readReceipts = try await clientSession.readReceipts(for: localStore, accountID: actorUserID,
                receipts: readReceiptOperations, transport: transport)
        } else {
            readReceipts = .init(accountID: actorUserID, store: localStore, receipts: readReceiptOperations, transport: transport)
        }
        self.readReceipts = readReceipts
        let personalPreferences = PersonalPreferenceService(accountID: actorUserID, store: localStore, transport: transport,
            recovery: try HTTPPersonalPreferenceRecoveryClient(roomsEndpoint: configuration.endpoint("api/rooms"), credentials: accountHTTP, transport: accountHTTP))
        self.personalPreferences = personalPreferences
        let groupCapabilityOperations=GroupCapabilityOperationService(accountID:actorUserID,activationID:accountRuntime.ownerID,store:localStore,
            client:try HTTPGroupCapabilityOperationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        let directory = try HTTPPublicIdentityDirectory(endpoint: configuration.endpoint("api/public-identities/resolve"), actorUserID: actorUserID, credentials: accountHTTP, transport: accountHTTP)
        let invitationQueries = QueryCoordinator<Data>()
        let invitationReader = try HTTPGroupInvitationClient(baseURL: configuration.accountBaseURL, credentials: accountHTTP, transport: accountHTTP,
            queries: invitationQueries, queryScope: accountRuntime.queryScope(accountID: actorUserID.rawValue, authorizationDomain: "groupInvitationManagement"))
        let invitations = InvitationOperationService(accountID: actorUserID, activationID: accountRuntime.ownerID, store: localStore,
            client: try HTTPInvitationOperationClient(baseURL: configuration.accountBaseURL, credentials: accountHTTP, transport: accountHTTP),
            secrets: KeychainInvitationSecretStore(installationBinding: try await localStore.boundInstallationBinding()))
        let contacts: ContactService
        let groups: GroupService
        if let clientSession {
            contacts = try await clientSession.contacts(for: localStore, accountID: actorUserID,
                social: socialOperations, direct: directRoomOperations, directory: directory)
            groups = try await clientSession.groups(for: localStore, accountID: actorUserID, transport: transport,
                invitationReader: invitationReader, creation: groupCreationOperations, membership: membershipOperations,
                capabilities: groupCapabilityOperations, invitations: invitations, administration: memberAdministrationOperations,
                closeQueries: { await invitationQueries.closeAndDrain() })
        } else {
            contacts = .init(accountID: actorUserID, store: localStore, social: socialOperations, direct: directRoomOperations, directory: directory)
            groups = .init(accountID: actorUserID, store: localStore, transport: transport,
                invitationReader: invitationReader, creation: groupCreationOperations, membership: membershipOperations,
                capabilities: groupCapabilityOperations, invitations: invitations, administration: memberAdministrationOperations,
                closeQueries: { await invitationQueries.closeAndDrain() })
        }
        self.contacts = contacts; self.groups = groups
        let forwardPlanOperations=ForwardPlanOperationService(accountID:actorUserID,store:localStore,
            client:try HTTPForwardPlanOperationClient(baseURL:configuration.accountBaseURL,credentials:accountHTTP,transport:accountHTTP))
        self.forwardPlanOperations=forwardPlanOperations
        let messages: MessageService
        if let clientSession {
            messages = try await clientSession.messages(for: localStore, accountID: actorUserID,
                sends: messageSendOperations, mutations: messageMutationOperations,
                forwards: forwardPlanOperations)
        } else {
            messages = MessageService(accountID: actorUserID, store: localStore, sends: messageSendOperations,
                mutations: messageMutationOperations, forwards: forwardPlanOperations)
        }
        self.messages = messages
        let mediaDownloadResolver = try HTTPMediaDownloadTargetResolver(
            endpoint: configuration.mediaEdgeEndpoint,
            credentials: accountHTTP, transport: accountHTTP
        )
        self.mediaDownloadResolver = mediaDownloadResolver
        let mediaDownloader = ClientMediaDownloadService(
            targetResolver: mediaDownloadResolver,
            byteTransfer: URLSessionMediaByteTransfer(scheduler: accountRuntime.scheduler, diagnostics: accountRuntime.networkDiagnostics)
        )
        let profilePresentations = ProfilePresentationRepository(actorUserID: actorUserID, deviceID: deviceID,
            reader: try HTTPProfilePresentationClient(endpoint: configuration.endpoint("api/profile-presentations/batch"),
                credentials: accountHTTP, transport: accountHTTP),
            nicknameRevisions: { try await localStore.groupNicknameRevisions(keys: $0) },
            aliasRevisions: { try await localStore.contactAliasRevisions(keys: $0) },
            localDisplayJournal: try await localStore.localProfileDisplayJournal(accountID: actorUserID))
        self.profilePresentations = profilePresentations
        let names = NameOperationService(accountID: actorUserID, store: localStore,
            client: try HTTPNameOperationClient(endpoint: configuration.endpoint("api/profile-presentations"),
                credentials: accountHTTP, transport: accountHTTP),
            didCommit: { await profilePresentations.invalidateEditedName($0) })
        let profiles: ProfileService
        if let clientSession {
            profiles = try await clientSession.profiles(for: localStore, accountID: actorUserID, presentations: profilePresentations, names: names)
        } else { profiles = .init(accountID: actorUserID, store: localStore, presentations: profilePresentations, names: names) }
        self.profiles = profiles; self.nameOperations = profiles.names
        let profileRepository = profiles.projections
        self.profileRepository = profileRepository
        let syncEngine = SyncEngine(transport: transport, store: localStore, capabilityProfile: "base")
        let backgroundConnection = TLSFrameConnection(endpoint: configuration.realtimeEndpoint, frameLimits: frameLimits, workScheduler: accountRuntime.scheduler, workService: "realtime-background")
        let backgroundTransport = ProtobufSyncTransport(wire: backgroundConnection, protocolVersion: UInt8(IMProtocolVersion.current))
        let backgroundPersonalSync = SyncEngine(transport: backgroundTransport, store: localStore, capabilityProfile: "base", maxRecords: 100)
        let backgroundRecovery = RoomRecoveryRunner(
            engine: RoomRecoveryEngine(transport: backgroundTransport, latestVisible: backgroundTransport, store: localStore,
                groupEvents: GroupEventSyncEngine(transport: backgroundTransport, store: localStore, pageSize: 100),
                didPersistProgress: { room, cursor in
                    try await backgroundTransport.enqueueDeviceRoomProgress(roomID: room, appliedThrough: cursor)
                }),
            source: backgroundConnection, personalSync: backgroundPersonalSync)
        backgroundSync = BackgroundSyncRunner(
            connection: RealtimeSessionCoordinator(authSession: authSession, connection: backgroundConnection, supportedCapabilityProfiles: ["base"]),
            syncEngine: backgroundPersonalSync,
            roomSync: { pages in
                let credentials = try await authSession.realtimeCredentials()
                try await authSession.requireAuthenticatedEpoch(authEpoch)
                let result = try await backgroundRecovery.runBounded(userID: credentials.userID, maximumPages: pages)
                try await backgroundTransport.flushDeviceRoomProgressReports()
                return result
            }
        )
        let groupEventSync = GroupEventSyncEngine(transport: transport, store: localStore)
        let activeHybridGroupSynchronizer = RealtimeActiveHybridGroupSynchronizer(
            groupEventSync: groupEventSync,
            localStore: localStore,
            subscriptionTransport: transport,
            wakeSource: connection
        )
        let roomRecoveryEngine = RoomRecoveryEngine(transport: transport, latestVisible: transport, store: localStore, groupEvents: groupEventSync,
            didPersistProgress: { room, cursor in
                try await transport.enqueueDeviceRoomProgress(roomID: room, appliedThrough: cursor)
            }, observe: testRoomRecoveryObserver)
        let roomCatchUpWorker = RoomRecoveryRunner(engine: roomRecoveryEngine, source: connection, personalSync: syncEngine)
        let roomSubscriptions = RoomSubscriptionCoordinator(
            subscriptions: transport, activity: transport,
            groupEvents: connection, activityEvents: connection,
            isAuthorized: { roomID in
                try await localStore.groupEventAccess(roomID: roomID)?.isAuthorized == true
            },
            roomCursor: { roomID in
                guard let access = try await localStore.groupEventAccess(roomID: roomID), access.isAuthorized else {
                    throw RealtimeTransportError.server(code: "FORBIDDEN", retryable: false, retryAfterSeconds: 0, currentRevision: nil)
                }
                return try await localStore.groupEventCursor(roomID: roomID)
            }, receiveAccountEvent: { hint in
                guard try await localStore.groupEventAccess(roomID: hint.roomID)?.isAuthorized == true else {
                    return false
                }
                let caughtUp = try await groupEventSync.applyOnlineEvents(hint)
                let persisted = try await localStore.groupEventCursor(roomID: hint.roomID)
                try await transport.enqueueDeviceRoomProgress(roomID: hint.roomID, appliedThrough: min(persisted, hint.highWatermark))
                return caughtUp
            }, recoverAccountEvent: { hint in
                // Only a gap that outlives the bounded online grace becomes
                // durable recovery work. This also retains unknown-authority H.
                try await roomCatchUpWorker.retainOnlineRoomHead(roomID: hint.roomID,
                    highWatermark: hint.highWatermark, userID: actorUserID)
            }
        )
        self.roomSubscriptions = roomSubscriptions
        makeAuthorPresentationCoordinator = { profiles in
            .init(rooms: roomSubscriptions, source: connection, subscriptions: transport, profiles: profiles)
        }
        let coordinator = RealtimeSessionCoordinator(
            authSession: authSession,
            connection: connection,
            supportedCapabilityProfiles: ["base"]
        )
        localStore.installNetworkDiagnostics(accountRuntime.networkDiagnostics)
        let projectionChangeNotifier = ProjectionChangeNotifier(localStore: localStore)
        self.roomRecovery = roomCatchUpWorker
        let activity = DefaultClientRuntimeActivity(
            syncEngine: syncEngine,
            availabilitySource: connection,
            heartbeatSender: transport,
            heartbeatInterval: .seconds(30),
            afterDurableSynchronization: {
                // Request bounded room work after priority commands; the
                // runtime-owned worker continues without blocking startup.
                await roomCatchUpWorker.requestCatchUp()
                await roomSubscriptions.authorityDidChange()
                // Durable security invalidations already remove local display facts.
                // Only visible presentation demand may request fresh authority.
            },
            roomSubscriptionLoop: { connectionID in
                guard let connectionID else { throw TLSFrameConnectionError.notConnected }
                try await roomSubscriptions.run(connectionID: connectionID)
            },
            roomCatchUpLoop: {
                let credentials = try await authSession.realtimeCredentials()
                try await authSession.requireAuthenticatedEpoch(authEpoch)
                try await roomCatchUpWorker.run(userID: credentials.userID)
            },
            policyRecoveryLoops: [
                // A fresh loop owner per authenticated connection prevents an
                // old cancelled read from owning the replacement session.
                { try await RolePolicyRecoveryRunner(store: localStore, transport: transport).run() },
                {
                    try await MessageSendNetworkRecoveryRunner(store: localStore, accountID: actorUserID) {
                        guard let session = await connection.messageSendSession(), session.accountID == actorUserID else { return false }
                        try await authSession.requireAuthenticatedEpoch(authEpoch)
                        return true
                    }.run()
                },
                {
                    let loop = UUID()
                    await coverage.begin(loop)
                    await withTaskGroup(of: Void.self) { group in
                        group.addTask {
                            while !Task.isCancelled {
                                await coverage.updateSyncPhase(roomRecoveryEngine.phase, loop: loop)
                                do { try await Task.sleep(for: .seconds(1)) }
                                catch { return }
                            }
                        }
                        for await value in await connection.realtimeCoverageChanges() {
                            guard !Task.isCancelled else { break }
                            await coverage.receive(value, loop: loop, account: actorUserID)
                        }
                        group.cancelAll()
                    }
                    await coverage.end(loop)
                },
                {
                    for try await policy in localStore.publicationPolicyUpdates() {
                        try Task.checkCancellation()
                        try await transport.setPresencePublicationMode(policy.allowsOnlinePresence ? .allowWhenAuthorized:.suppressed)
                    }
                },
                { try await transport.runDeviceRoomProgressReports() }
            ]
        )
        runtime = .init(connection: coordinator, activity: activity)
        self.projectionChangeNotifier = projectionChangeNotifier
        self.activeHybridGroupSynchronizer = activeHybridGroupSynchronizer
        sender = OperationConversationSender(service: messages)
        messageWithdrawer = OperationMessageWithdrawer(service: messages)
        messageEditor = OperationMessageEditor(service: messages)
        readReceiptReporter = OperationConversationReadReporter(service: readReceipts)
        conversationStateChanger = OutboxConversationStateChanger(service: personalPreferences)
        favoriteSnapshots = try FavoriteSnapshotService(store: localStore, client: HTTPFavoriteSnapshotClient(baseURL: configuration.accountBaseURL, credentials: accountHTTP, transport: accountHTTP))
        groupMessagePinner = OperationGroupMessagePinner(service:groups.capabilities)
        messageForwarder = OperationMessageForwarder(service: messages)
        groupAnnouncementManager = OperationGroupAnnouncementManager(service:groups.capabilities)
        groupMemberRoleChanger = OperationGroupMemberRoleChanger(service:groups.capabilities)
        groupRolePolicyChanger = OperationGroupRolePolicyChanger(service:groups.capabilities)
        groupReadReceiptReader = RealtimeGroupReadReceiptReader(service: readReceipts)
        conversationLiveActivity = RealtimeConversationLiveActivity(transport: transport, events: connection,localStore:localStore)
        let resourceControl = try HTTPResourceUploadClient(endpoint: configuration.endpoint("api/resource-uploads"), credentials: accountHTTP, transport: accountHTTP)
        let resourceEngine = ResourceTransferEngine(store: localStore, control: resourceControl, executor: URLSessionResourcePlanExecutor(scheduler: accountRuntime.scheduler, diagnostics: accountRuntime.networkDiagnostics), resources: resourceCenter,
            capabilities: ResourceCapabilitiesCache(reader: resourceControl))
        self.resourceTransfers = resourceEngine
        try await resourceCenter.attachUploads(resourceEngine)
        let resourceImports = try HTTPResourceImportClient(endpoint: configuration.endpoint("api/resource-imports"), credentials: accountHTTP, transport: accountHTTP)
        let groupAvatarCommands = try HTTPGroupAvatarCommandClient(roomsEndpoint: configuration.endpoint("api/rooms"),
            actorUserID: actorUserID, credentials: accountHTTP, transport: accountHTTP)
        let groupAvatarIntents = GroupAvatarIntentEngine(actorUserID: actorUserID, store: localStore,
            transfers: resourceEngine, submissions: groupAvatarCommands, recovery: groupAvatarCommands)
        self.groupAvatarIntents = groupAvatarIntents
        let groupReader = try HTTPGroupAvatarPresentationClient(roomsEndpoint: configuration.endpoint("api/rooms"),
            actorUserID: actorUserID, credentials: accountHTTP, transport: accountHTTP)
        let groupAvatarManager = GroupAvatarManagementService(actorUserID: actorUserID, deviceID: deviceID,
            store: localStore, intents: groupAvatarIntents, reader: groupReader,
            capabilities: resourceControl, resources: resourceCenter)
        self.groupAvatarManager = groupAvatarManager
        let cache = try await resourceCenter.downloadCache(using: mediaDownloader)
        let resources: ResourceService
        if let clientSession {
            resources = try await clientSession.resources(for: localStore, accountID: actorUserID, library: resourceCenter,
                uploads: resourceEngine, downloads: cache, groupAvatars: groupAvatarManager.business)
        } else { resources = .init(accountID: actorUserID, store: localStore, library: resourceCenter,
            uploads: resourceEngine, downloads: cache, groupAvatars: groupAvatarManager.business) }
        self.resources = resources
        let durableSender = DurableConversationSendService(store: localStore, engine: resourceEngine, resources: resourceCenter, messageOperations:messageSendOperations, messages: messages, resourceBusiness: resources,
            imports: resourceImports, groupAvatars: groupAvatarIntents, groupAvatarManager: groupAvatarManager)
        attachmentUploader = ForegroundConversationAttachmentUploader(durable: durableSender)
        let foregroundMediaDownloader = ForegroundConversationMediaDownloader(
            cache: cache, center: resourceCenter, business: resources
        )
        self.mediaDownloader = foregroundMediaDownloader
        self.mediaCacheMaintenance = foregroundMediaDownloader
        directConversationOpener = OperationDirectConversationOpener(service:contacts.directConversations)
        groupConversationCreator = OperationGroupConversationCreator(service:groups.creation)
        groupMemberDirectory = RealtimeGroupMemberDirectory(transport: groups)
        groupMembershipChanger = OperationGroupMembershipChanger(service:groups.membership)
        groupMemberMuter = OperationGroupMemberAdministrator(service:groups.administration)
        moderatedGroupMemberRemover = OperationGroupMemberAdministrator(service:groups.administration)
        strangerMessagePreferenceUpdater = OperationStrangerMessagePreferenceUpdater(service:accountPreferences)
        userAddPreferenceUpdater = OperationUserAddPreferenceUpdater(service:accountPreferences)
        readReceiptPreferenceUpdater = OperationReadReceiptPreferenceUpdater(service:accountPreferences)
        let liveActivityPreferenceService = OperationLiveActivityPreferenceUpdater(service:accountPreferences)
        liveActivityPreferenceUpdater = liveActivityPreferenceService
        liveActivityPreferenceReader = liveActivityPreferenceService
        userBlockChanger = OperationUserBlockChanger(service:contacts.relationships)
        relationshipChanger = OperationRelationshipChanger(service:contacts.relationships)
    }

    let directConversationOpener: any DirectConversationOpening
    let groupConversationCreator: any GroupConversationCreating
    let groupMemberDirectory: any GroupMemberDirectoryReading
    let groupMembershipChanger: any GroupMembershipChanging
    let groupMemberMuter: any GroupMemberMuting
    let moderatedGroupMemberRemover: any ModeratedGroupMemberRemoving
    let strangerMessagePreferenceUpdater: any StrangerMessagePreferenceUpdating
    let userAddPreferenceUpdater: any UserAddPreferenceUpdating
    let readReceiptPreferenceUpdater: any ReadReceiptPreferenceUpdating
    let liveActivityPreferenceUpdater: any LiveActivityPreferenceUpdating
    let liveActivityPreferenceReader: any LiveActivityPreferenceReading
    let userBlockChanger: any UserBlockChanging
    let relationshipChanger: any RelationshipChanging
}

protocol AccountPreferenceManaging:Sendable {
    var accountPreferenceService:AccountPreferenceService { get }
}
extension OperationStrangerMessagePreferenceUpdater:AccountPreferenceManaging { nonisolated var accountPreferenceService:AccountPreferenceService { service } }
extension OperationUserAddPreferenceUpdater:AccountPreferenceManaging { nonisolated var accountPreferenceService:AccountPreferenceService { service } }
extension OperationReadReceiptPreferenceUpdater:AccountPreferenceManaging { nonisolated var accountPreferenceService:AccountPreferenceService { service } }
extension OperationLiveActivityPreferenceUpdater:AccountPreferenceManaging { nonisolated var accountPreferenceService:AccountPreferenceService { service } }
