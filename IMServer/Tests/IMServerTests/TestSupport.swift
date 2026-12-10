@testable import IMServerApplication
@testable import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import IMActorContracts
import SwiftProtobuf
import Synchronization
@testable import IMServer
@testable import IMServerInfrastructure
@testable import IMServerGateway

final class TelemetryTestClock: Sendable {
    private let wall = Mutex(Date(timeIntervalSince1970: 1_750_000_000))
    private let instant = Mutex(ContinuousClock.now)
    func now() -> Date { wall.withLock { $0 } }
    func monotonicNow() -> ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(by duration: Duration, wallShift: Double) {
        instant.withLock { $0 = $0.advanced(by: duration) }
        wall.withLock { $0 = $0.addingTimeInterval(wallShift) }
    }
}

struct DictionaryRuntimeEnvironment: RuntimeEnvironment, Sendable {
    private let values: [String: String]

    init(_ values: [String: String]) {
        self.values = values
    }

    func value(for key: String) -> String? {
        values[key]
    }
}

struct SingleUserShardRouter: UserShardRouter {
    private let route: UserShardRoute

    init(route: UserShardRoute) {
        self.route = route
    }

    func routes(for users: [UserID]) async throws -> [UserShardRoute] {
        Array(repeating: route, count: users.count)
    }
}

actor InMemoryTelemetrySink: TelemetrySink {
    private var recordedEvents: [TelemetryEvent] = []

    func record(_ event: TelemetryEvent) {
        recordedEvents.append(event)
    }

    func events() -> [TelemetryEvent] {
        recordedEvents
    }
}

struct DiscardingTelemetrySink: TelemetrySink {
    func record(_: TelemetryEvent) async {}
}

private struct UnsupportedGatewayTestDependency: Error,
    GatewayMessageSendOperationHandling,
    GatewayReadReceiptHandling,
    GatewayLiveActivityHandling,
    GatewayGroupEventLogHandling,
    GatewayRoomMembershipDirectoryHandling,
    RoomRecoveryCommandHandling,
    AccountRoomChangesStarting,
    GatewayConversationCapabilitiesHandling,
    GroupRolePolicyBaselineReading
{
    var managesForegroundWriteAdmission: Bool { false }
    func sendOperation(_: MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult { throw self }
    func recoverSendOperation(_: MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult { throw self }
    func startAccountRoomChanges(connectionID _: UUID, userID _: UserID) async throws -> String { throw self }
    func list(_: IMUserRoomDirectoryList, actorUserID _: UserID) async throws -> IMEnvelope { throw self }
    func batch(_: IMRoomLatestVisibleBatch, actorUserID _: UserID) async throws -> IMEnvelope { throw self }
    func batch(_: IMRoomSyncStateBatch, actorUserID _: UserID) async throws -> IMEnvelope { throw self }
    func record(_: AuthenticatedReadReceipt) async throws -> ReadReceiptOutcome { throw self }
    func setPreferences(actorUserID _: UserID, operationID _: ReadReceiptPreferenceOperationID, allowsDirectReadReceipts _: Bool, allowsGroupReadReceipts _: Bool) async throws -> SetReadReceiptPreferencesOutcome { throw self }
    func readers(roomID _: RoomID, messageID _: MessageID, actorUserID _: UserID, cursor _: String?, pageSize _: Int) async throws -> ReadReceiptReadersPage { throw self }
    func setPreferences(_: SetLiveActivityPreferencesCommand, now _: Date) async throws -> SetLiveActivityPreferencesOutcome { throw self }
    func preferences(userID _: UserID, now _: Date) async throws -> LiveActivityPreferences { throw self }
    func presence(roomID _: RoomID, viewerUserID _: UserID, now _: Date) async throws -> PresenceState { throw self }
    func authorizeTyping(roomID _: RoomID, actorUserID _: UserID, now _: Date) async throws { throw self }
    func pull(roomID _: RoomID, actorUserID _: UserID, afterRoomSequence _: UInt64, pageSize _: Int) async throws -> GroupEventLogPage { throw self }
    func subscribe(roomID _: RoomID, actorUserID _: UserID) async throws -> GroupEventSubscription { throw self }
    func list(_: RoomMembershipDirectoryRequest) async throws -> RoomMembershipDirectoryPage { throw self }
    func setConversationState(actorUserID _: UserID, command _: ConversationStateCommand) async throws -> PersonalPreferenceReceipt { throw self }
    func readRolePolicyBaseline(roomID _: RoomID, actorUserID _: UserID) async throws -> GroupRolePolicyBaseline { throw self }
}

func makeGatewayDomainCommandHandler(
    messageSendOperations: (any GatewayMessageSendOperationHandling)? = nil,
    readReceipt: ReadReceiptTestService? = nil,
    liveActivity: LiveActivityService? = nil,
    groupEventLog: GroupEventLogService? = nil,
    membershipDirectory: MembershipDirectoryTestService? = nil,
    roomRecovery: (any RoomRecoveryCommandHandling)? = nil,
    accountChanges: (any AccountRoomChangesStarting)? = nil,
    conversationCapabilities: ConversationCapabilitiesTestService? = nil,
    groupRolePolicyBaseline: (any GroupRolePolicyBaselineReading)? = nil,
    sync: SyncService,
    telemetry: any TelemetrySink = DiscardingTelemetrySink(),
    databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
    roomCommandsHostAdmitted: Bool = false,
    maximumGroupEventPagePayloadBytes: Int = 48 * 1_024,
    now: @escaping @Sendable () -> Date = Date.init,
    monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
) -> GatewayDomainCommandHandler {
    let unsupported = UnsupportedGatewayTestDependency()
    return GatewayDomainCommandHandler(
        readReceiptHandler: readReceipt.map { $0 as any GatewayReadReceiptHandling } ?? unsupported,
        messageSendOperations: messageSendOperations ?? unsupported,
        liveActivityHandler: liveActivity.map { $0 as any GatewayLiveActivityHandling } ?? unsupported,
        groupEventLogHandler: groupEventLog.map { $0 as any GatewayGroupEventLogHandling } ?? unsupported,
        membershipDirectoryHandler: membershipDirectory.map { $0 as any GatewayRoomMembershipDirectoryHandling } ?? unsupported,
        roomRecovery: roomRecovery ?? unsupported,
        accountChanges: accountChanges ?? unsupported,
        conversationCapabilitiesHandler: conversationCapabilities.map { $0 as any GatewayConversationCapabilitiesHandling } ?? unsupported,
        groupRolePolicyBaseline: groupRolePolicyBaseline ?? unsupported,
        sync: sync,
        telemetry: telemetry,
        databaseWorkAdmission: databaseWorkAdmission,
        roomCommandsHostAdmitted: roomCommandsHostAdmitted,
        maximumGroupEventPagePayloadBytes: maximumGroupEventPagePayloadBytes,
        now: now,
        monotonicNow: monotonicNow
    )
}

/// Fixtures whose online route port is tested separately need no broker registration.
struct TestLocalRoomChangeInterest: GroupEventWakeInterestManaging {
    func activate(roomID: RoomID) async throws { try Task.checkCancellation() }
    func deactivate(roomID: RoomID) async {}
}

struct AllowingGatewayCommandAdmission: AuthenticatedGatewayCommandAdmitting {
    func admit(identity _: AuthenticatedConnection, cost _: Int, now _: Date) -> Bool {
        true
    }
}

struct FixedUserShardRouteFence: UserShardRouteFencing {
    let route: UserShardRoute
    let database: any Database

    func withCurrentRoute<Result: Sendable>(
        for _: UserID,
        _ operation: @escaping @Sendable (UserShardRoute, any Database) async throws -> Result
    ) async throws -> Result {
        try await operation(route, database)
    }
}

struct DiscardingUserShardProjectionDelivery: UserShardProjectionDelivering {
    func deliverToCurrentShard(
        userID _: UserID,
        sourceEventID _: EventID,
        projectionKinds _: Set<String>
    ) async throws -> UInt64? {
        nil
    }
}

extension PostgresRoomWriteStore {
    init(database: any Database) {
        self.init(
            database: database,
            strangerMessagePolicy: try! .init(maximumMessagesPerWindow: 3, window: 86_400),
            contentReviewMode: .enabled)
    }

    init(database: any Database, contentReviewMode: ContentReviewMode) {
        self.init(
            database: database,
            strangerMessagePolicy: try! .init(maximumMessagesPerWindow: 3, window: 86_400),
            contentReviewMode: contentReviewMode)
    }

    init(database: any Database, strangerMessagePolicy: StrangerMessagePolicy) {
        self.init(
            database: database,
            strangerMessagePolicy: strangerMessagePolicy,
            contentReviewMode: .enabled)
    }

}

extension PostgresMessageEditStore {
    init(database: any Database) {
        self.init(database: database, contentReviewMode: .enabled)
    }
}

extension PostgresReadReceiptStore {
    init(database: any Database) {
        self.init(database: database, projectionDelivery: DiscardingUserShardProjectionDelivery())
    }
}

extension PostgresDirectMessagingStore {
    /// Explicitly co-located fixture only. Split fixtures supply their control
    /// identity reader through the production initializer instead.
    init(database: any Database) {
        self.init(database: database, identityReader: PostgresDirectRoomIdentityReader(database: database),
            projectionDelivery: DiscardingUserShardProjectionDelivery())
    }
    init(database: any Database, projectionDelivery: any UserShardProjectionDelivering) {
        self.init(database: database, identityReader: PostgresDirectRoomIdentityReader(database: database),
            projectionDelivery: projectionDelivery)
    }
}

// Existing presentation tests assert domain values; this accessor explicitly checks
// the new immutable terminal receipt before exposing its committed payload.
extension ContactAliasUpdateReceipt {
    var committedValue:ContactAlias { get throws { switch outcome {
        case .committed(let value):return value
        case .rejected(.revisionConflict(let current)):throw ProfilePresentationError.revisionConflict(current)
        case .rejected(.permissionDenied):throw ProfilePresentationError.forbidden
        default:throw ProfilePresentationError.corruptPersistenceState
    } } }
}
extension GroupNicknameUpdateReceipt {
    var committedValue:GroupMemberPresentation { get throws { switch outcome {
        case .committed(let value):return value
        case .rejected(.revisionConflict(let current)):throw ProfilePresentationError.revisionConflict(current)
        case .rejected(.permissionDenied):throw ProfilePresentationError.forbidden
        default:throw ProfilePresentationError.corruptPersistenceState
    } } }
}
extension ActorGroupNicknameUpdateWire {
    init(roomID:RoomID,actorUserID:UserID,operationID:GroupNicknameOperationID,expectedRevision:ProfileRevision?,nickname:String?) {
        self.init(command:try! .init(actorUserID:actorUserID,roomID:roomID,operationID:operationID,expectedRevision:expectedRevision,nickname:nickname,firstSubmissionDeadlineMilliseconds:UInt64(Int64.max)))
    }
}

enum TestWirePayloads {
    static let validHexDigest = String(repeating: "a", count: 64)
    static let alternateHexDigest = String(repeating: "b", count: 64)

    static func roomAccepted(
        roomID: UUID = UUID(),
        messageID: UUID = UUID(),
        roomSequence: UInt64 = 1,
        timelineSequence: UInt64? = nil,
        messageRevision: UInt64 = 1,
        senderUserID: UUID = UUID(),
        text: String = "hello",
        mediaIDs: [UUID] = [],
        mediaPresentations: [IMMediaPresentation] = [],
        mentionUserIDs: [UUID] = [],
        mentionsEveryone: Bool = false,
        entities: [IMMessageEntity] = [],
        replyToMessageID: UUID? = nil,
        forwardedFromMessageID: UUID? = nil,
        forwardedFromUserID: UUID? = nil,
        serverCreatedAtMs: Int64 = 1_750_000_000_000,
        isWithdrawn: Bool = false
    ) -> IMRoomEventPayload {
        var accepted = IMRoomMessageAcceptedPayload()
        accepted.roomID = roomID.wireBytes
        accepted.messageID = messageID.wireBytes
        accepted.roomSequence = roomSequence
        accepted.timelineSequence = timelineSequence ?? roomSequence
        accepted.messageRevision = messageRevision
        accepted.senderUserID = senderUserID.wireBytes
        accepted.text = text
        accepted.mediaIds = mediaIDs.map(\.wireBytes)
        accepted.mediaPresentations = mediaPresentations
        accepted.mentionUserIds = mentionUserIDs.map(\.wireBytes)
        accepted.mentionsEveryone = mentionsEveryone
        accepted.entities = entities
        if let replyToMessageID { accepted.replyToMessageID = replyToMessageID.wireBytes }
        if let forwardedFromMessageID { accepted.forwardedFromMessageID = forwardedFromMessageID.wireBytes }
        if let forwardedFromUserID { accepted.forwardedFromUserID = forwardedFromUserID.wireBytes }
        accepted.serverCreatedAtMs = serverCreatedAtMs
        accepted.isWithdrawn = isWithdrawn
        var payload = IMRoomEventPayload()
        payload.messageAccepted = accepted
        return payload
    }

    static func roomAcceptedData(
        roomID: UUID = UUID(),
        messageID: UUID = UUID(),
        roomSequence: UInt64 = 1,
        timelineSequence: UInt64? = nil,
        messageRevision: UInt64 = 1,
        senderUserID: UUID = UUID(),
        text: String = "hello",
        mediaIDs: [UUID] = [],
        mediaPresentations: [IMMediaPresentation] = [],
        mentionUserIDs: [UUID] = [],
        mentionsEveryone: Bool = false,
        entities: [IMMessageEntity] = [],
        replyToMessageID: UUID? = nil,
        forwardedFromMessageID: UUID? = nil,
        forwardedFromUserID: UUID? = nil,
        serverCreatedAtMs: Int64 = 1_750_000_000_000,
        isWithdrawn: Bool = false
    ) throws -> Data {
        try roomAccepted(
            roomID: roomID,
            messageID: messageID,
            roomSequence: roomSequence,
            timelineSequence: timelineSequence,
            messageRevision: messageRevision,
            senderUserID: senderUserID,
            text: text,
            mediaIDs: mediaIDs,
            mediaPresentations: mediaPresentations,
            mentionUserIDs: mentionUserIDs,
            mentionsEveryone: mentionsEveryone,
            entities: entities,
            replyToMessageID: replyToMessageID,
            forwardedFromMessageID: forwardedFromMessageID,
            forwardedFromUserID: forwardedFromUserID,
            serverCreatedAtMs: serverCreatedAtMs,
            isWithdrawn: isWithdrawn
        ).serializedDeterministicData()
    }

    static func roomEdited(
        roomID: UUID = UUID(),
        roomSequence: UInt64 = 2,
        messageID: UUID = UUID(),
        messageRevision: UInt64 = 2,
        text: String = "edited",
        entities: [IMMessageEntity] = [],
        actorUserID: UUID? = nil,
        serverCreatedAtMs: Int64? = 1_750_000_000_000,
        replacement: IMRoomMessageEditReplacement? = nil
    ) -> IMRoomEventPayload {
        var edited = IMRoomMessageEditedPayload()
        edited.roomID = roomID.wireBytes
        edited.roomSequence = roomSequence
        edited.messageID = messageID.wireBytes
        edited.messageRevision = messageRevision
        edited.text = text
        edited.entities = entities
        if let actorUserID { edited.actorUserID = actorUserID.wireBytes }
        if let serverCreatedAtMs { edited.serverCreatedAtMs = serverCreatedAtMs }
        if let replacement { edited.replacement = replacement }
        var payload = IMRoomEventPayload()
        payload.messageEdited = edited
        return payload
    }

    static func roomEditedData(
        roomID: UUID = UUID(),
        roomSequence: UInt64 = 2,
        messageID: UUID = UUID(),
        messageRevision: UInt64 = 2,
        text: String = "edited",
        entities: [IMMessageEntity] = [],
        actorUserID: UUID? = nil,
        serverCreatedAtMs: Int64? = 1_750_000_000_000,
        replacement: IMRoomMessageEditReplacement? = nil
    ) throws -> Data {
        try roomEdited(
            roomID: roomID,
            roomSequence: roomSequence,
            messageID: messageID,
            messageRevision: messageRevision,
            text: text,
            entities: entities,
            actorUserID: actorUserID,
            serverCreatedAtMs: serverCreatedAtMs,
            replacement: replacement
        ).serializedDeterministicData()
    }

    static func roomTombstone(
        kind: IMRoomMessageTombstoneKind = .withdrawn,
        roomID: UUID = UUID(),
        roomSequence: UInt64 = 2,
        messageID: UUID = UUID(),
        messageRevision: UInt64 = 2,
        actorUserID: UUID? = nil,
        serverCreatedAtMs: Int64? = 1_750_000_000_000
    ) -> IMRoomEventPayload {
        var tombstone = IMRoomMessageTombstonePayload()
        tombstone.kind = kind
        tombstone.roomID = roomID.wireBytes
        tombstone.roomSequence = roomSequence
        tombstone.messageID = messageID.wireBytes
        tombstone.messageRevision = messageRevision
        if let actorUserID { tombstone.actorUserID = actorUserID.wireBytes }
        if let serverCreatedAtMs { tombstone.serverCreatedAtMs = serverCreatedAtMs }
        var payload = IMRoomEventPayload()
        payload.messageTombstone = tombstone
        return payload
    }

    static func roomTombstoneData(
        kind: IMRoomMessageTombstoneKind = .withdrawn,
        roomID: UUID = UUID(),
        roomSequence: UInt64 = 2,
        messageID: UUID = UUID(),
        messageRevision: UInt64 = 2,
        actorUserID: UUID? = nil,
        serverCreatedAtMs: Int64? = 1_750_000_000_000
    ) throws -> Data {
        try roomTombstone(
            kind: kind,
            roomID: roomID,
            roomSequence: roomSequence,
            messageID: messageID,
            messageRevision: messageRevision,
            actorUserID: actorUserID,
            serverCreatedAtMs: serverCreatedAtMs
        ).serializedDeterministicData()
    }

    static func roomCreated(
        roomID: UUID = UUID(),
        ownerUserID: UUID = UUID(),
        title: String = "Group",
        capacityClass: IMGroupCapacityClass = .standard,
        membershipRevision: UInt64 = 1,
        createdAtMs: Int64 = 1_750_000_000_000
    ) -> IMRoomEventPayload {
        var created = IMGroupCreatedPayload()
        created.roomID = roomID.wireBytes
        created.ownerUserID = ownerUserID.wireBytes
        created.title = title
        created.capacityClass = capacityClass
        created.membershipRevision = membershipRevision
        created.createdAtMs = createdAtMs
        var payload = IMRoomEventPayload()
        payload.groupCreated = created
        return payload
    }

    static func roomCreatedData(
        roomID: UUID = UUID(),
        ownerUserID: UUID = UUID(),
        title: String = "Group",
        capacityClass: IMGroupCapacityClass = .standard,
        membershipRevision: UInt64 = 1,
        createdAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try roomCreated(
            roomID: roomID,
            ownerUserID: ownerUserID,
            title: title,
            capacityClass: capacityClass,
            membershipRevision: membershipRevision,
            createdAtMs: createdAtMs
        ).serializedDeterministicData()
    }

    static func roomMembershipChanged(
        roomID: UUID = UUID(),
        action: IMMembershipChangeAction = .add,
        targetUserID: UUID = UUID(),
        membershipRevision: UInt64 = 1,
        ownerUserID: UUID = UUID(),
        title: String = "Group",
        capacityClass: IMGroupCapacityClass = .standard,
        createdAtMs: Int64 = 1_750_000_000_000,
        roomSequence: UInt64? = nil,
        actorUserID: UUID? = nil,
        serverCreatedAtMs: Int64? = nil,
        moderationReasonCode: String? = nil
    ) -> IMRoomEventPayload {
        var changed = IMGroupMembershipChangedPayload()
        changed.roomID = roomID.wireBytes
        changed.action = action
        changed.targetUserID = targetUserID.wireBytes
        changed.membershipRevision = membershipRevision
        changed.ownerUserID = ownerUserID.wireBytes
        changed.title = title
        changed.capacityClass = capacityClass
        changed.createdAtMs = createdAtMs
        if let roomSequence { changed.roomSequence = roomSequence }
        if let actorUserID { changed.actorUserID = actorUserID.wireBytes }
        if let serverCreatedAtMs { changed.serverCreatedAtMs = serverCreatedAtMs }
        if let moderationReasonCode { changed.moderationReasonCode = moderationReasonCode }
        var payload = IMRoomEventPayload()
        payload.membershipChanged = changed
        return payload
    }

    static func roomMembershipChangedData(
        roomID: UUID = UUID(),
        action: IMMembershipChangeAction = .add,
        targetUserID: UUID = UUID(),
        membershipRevision: UInt64 = 1,
        ownerUserID: UUID = UUID(),
        title: String = "Group",
        capacityClass: IMGroupCapacityClass = .standard,
        createdAtMs: Int64 = 1_750_000_000_000,
        roomSequence: UInt64? = nil,
        actorUserID: UUID? = nil,
        serverCreatedAtMs: Int64? = nil,
        moderationReasonCode: String? = nil
    ) throws -> Data {
        try roomMembershipChanged(
            roomID: roomID,
            action: action,
            targetUserID: targetUserID,
            membershipRevision: membershipRevision,
            ownerUserID: ownerUserID,
            title: title,
            capacityClass: capacityClass,
            createdAtMs: createdAtMs,
            roomSequence: roomSequence,
            actorUserID: actorUserID,
            serverCreatedAtMs: serverCreatedAtMs,
            moderationReasonCode: moderationReasonCode
        ).serializedDeterministicData()
    }

    static func roomMemberMuted(
        roomID: UUID = UUID(),
        roomSequence: UInt64 = 1,
        actorUserID: UUID = UUID(),
        targetUserID: UUID = UUID(),
        muteUntilMs: Int64 = 1_750_000_060_000,
        serverCreatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMRoomEventPayload {
        var muted = IMRoomMemberMutedPayload()
        muted.roomID = roomID.wireBytes
        muted.roomSequence = roomSequence
        muted.actorUserID = actorUserID.wireBytes
        muted.targetUserID = targetUserID.wireBytes
        muted.muteUntilMs = muteUntilMs
        muted.serverCreatedAtMs = serverCreatedAtMs
        var payload = IMRoomEventPayload()
        payload.memberMuted = muted
        return payload
    }

    static func roomMemberMutedData(
        roomID: UUID = UUID(),
        roomSequence: UInt64 = 1,
        actorUserID: UUID = UUID(),
        targetUserID: UUID = UUID(),
        muteUntilMs: Int64 = 1_750_000_060_000,
        serverCreatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try roomMemberMuted(
            roomID: roomID,
            roomSequence: roomSequence,
            actorUserID: actorUserID,
            targetUserID: targetUserID,
            muteUntilMs: muteUntilMs,
            serverCreatedAtMs: serverCreatedAtMs
        ).serializedDeterministicData()
    }

    static func roomMemberRoleChanged(
        roomID: UUID = UUID(),
        targetUserID: UUID = UUID(),
        role: IMRoomMembershipRole = .admin,
        membershipRevision: UInt64 = 1,
        actorUserID: UUID? = nil,
        roomSequence: UInt64? = nil,
        serverCreatedAtMs: Int64? = 1_750_000_000_000
    ) -> IMRoomEventPayload {
        var roleChanged = IMRoomMemberRoleChangedPayload()
        roleChanged.roomID = roomID.wireBytes
        roleChanged.targetUserID = targetUserID.wireBytes
        roleChanged.role = role
        roleChanged.membershipRevision = membershipRevision
        if let actorUserID { roleChanged.actorUserID = actorUserID.wireBytes }
        if let roomSequence { roleChanged.roomSequence = roomSequence }
        if let serverCreatedAtMs { roleChanged.serverCreatedAtMs = serverCreatedAtMs }
        var payload = IMRoomEventPayload()
        payload.memberRoleChanged = roleChanged
        return payload
    }

    static func roomMemberRoleChangedData(
        roomID: UUID = UUID(),
        targetUserID: UUID = UUID(),
        role: IMRoomMembershipRole = .admin,
        membershipRevision: UInt64 = 1,
        actorUserID: UUID? = nil,
        roomSequence: UInt64? = nil,
        serverCreatedAtMs: Int64? = 1_750_000_000_000
    ) throws -> Data {
        try roomMemberRoleChanged(
            roomID: roomID,
            targetUserID: targetUserID,
            role: role,
            membershipRevision: membershipRevision,
            actorUserID: actorUserID,
            roomSequence: roomSequence,
            serverCreatedAtMs: serverCreatedAtMs
        ).serializedDeterministicData()
    }

    static func roomRolePermissionsChanged(
        roomID: UUID = UUID(),
        role: IMRoomMembershipRole = .member,
        permissions: [IMGroupPermissionKind] = [.sendMessages],
        revision: UInt64 = 1,
        actorUserID: UUID? = nil,
        roomSequence: UInt64? = nil,
        serverCreatedAtMs: Int64? = 1_750_000_000_000
    ) -> IMRoomEventPayload {
        var changed = IMRoomRolePermissionsChangedPayload()
        changed.roomID = roomID.wireBytes
        changed.role = role
        changed.permissions = permissions
        changed.revision = revision
        if let actorUserID { changed.actorUserID = actorUserID.wireBytes }
        if let roomSequence { changed.roomSequence = roomSequence }
        if let serverCreatedAtMs { changed.serverCreatedAtMs = serverCreatedAtMs }
        var payload = IMRoomEventPayload()
        payload.rolePermissionsChanged = changed
        return payload
    }

    static func roomRolePermissionsChangedData(
        roomID: UUID = UUID(),
        role: IMRoomMembershipRole = .member,
        permissions: [IMGroupPermissionKind] = [.sendMessages],
        revision: UInt64 = 1,
        actorUserID: UUID? = nil,
        roomSequence: UInt64? = nil,
        serverCreatedAtMs: Int64? = 1_750_000_000_000
    ) throws -> Data {
        try roomRolePermissionsChanged(
            roomID: roomID,
            role: role,
            permissions: permissions,
            revision: revision,
            actorUserID: actorUserID,
            roomSequence: roomSequence,
            serverCreatedAtMs: serverCreatedAtMs
        ).serializedDeterministicData()
    }

    static func roomGroupNicknameChanged(
        roomID: UUID = UUID(),
        targetUserID: UUID = UUID(),
        revision: UInt64 = 1,
        roomSequence: UInt64 = 1,
        serverCreatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMRoomEventPayload {
        var changed = IMRoomGroupNicknameChangedPayload()
        changed.roomID = roomID.wireBytes
        changed.targetUserID = targetUserID.wireBytes
        changed.revision = revision
        changed.roomSequence = roomSequence
        changed.serverCreatedAtMs = serverCreatedAtMs
        var payload = IMRoomEventPayload()
        payload.groupNicknameChanged = changed
        return payload
    }

    static func roomGroupNicknameChangedData(
        roomID: UUID = UUID(),
        targetUserID: UUID = UUID(),
        revision: UInt64 = 1,
        roomSequence: UInt64 = 1,
        serverCreatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try roomGroupNicknameChanged(
            roomID: roomID,
            targetUserID: targetUserID,
            revision: revision,
            roomSequence: roomSequence,
            serverCreatedAtMs: serverCreatedAtMs
        ).serializedDeterministicData()
    }

    static func roomGroupAvatarChanged(
        roomID: UUID = UUID(),
        revision: UInt64 = 1,
        roomSequence: UInt64 = 1,
        serverCreatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMRoomEventPayload {
        var changed = IMRoomGroupAvatarChangedPayload()
        changed.roomID = roomID.wireBytes
        changed.revision = revision
        changed.roomSequence = roomSequence
        changed.serverCreatedAtMs = serverCreatedAtMs
        var payload = IMRoomEventPayload()
        payload.groupAvatarChanged = changed
        return payload
    }

    static func roomGroupAvatarChangedData(
        roomID: UUID = UUID(),
        revision: UInt64 = 1,
        roomSequence: UInt64 = 1,
        serverCreatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try roomGroupAvatarChanged(
            roomID: roomID,
            revision: revision,
            roomSequence: roomSequence,
            serverCreatedAtMs: serverCreatedAtMs
        ).serializedDeterministicData()
    }

    static func personalStrangerPermission(
        allowsStrangerMessages: Bool = true,
        revision: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalStrangerMessagePermissionPayload()
        inner.allowsStrangerMessages = allowsStrangerMessages
        inner.revision = revision
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.strangerMessagePermission = inner
        return payload
    }

    static func personalStrangerPermissionData(
        allowsStrangerMessages: Bool = true,
        revision: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalStrangerPermission(
            allowsStrangerMessages: allowsStrangerMessages,
            revision: revision,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalUserAddPermission(
        allowsBeingAdded: Bool = true,
        revision: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalUserAddPermissionPayload()
        inner.allowsBeingAdded = allowsBeingAdded
        inner.revision = revision
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.userAddPermission = inner
        return payload
    }

    static func personalUserAddPermissionData(
        allowsBeingAdded: Bool = true,
        revision: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalUserAddPermission(
            allowsBeingAdded: allowsBeingAdded,
            revision: revision,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalRelationship(
        targetUserID: UUID = UUID(),
        state: IMRelationshipState = .accepted,
        requestedByUserID: UUID? = nil,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalRelationshipPayload()
        inner.targetUserID = targetUserID.wireBytes
        inner.state = state
        if let requestedByUserID { inner.requestedByUserID = requestedByUserID.wireBytes }
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.relationship = inner
        return payload
    }

    static func personalRelationshipData(
        targetUserID: UUID = UUID(),
        state: IMRelationshipState = .accepted,
        requestedByUserID: UUID? = nil,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalRelationship(
            targetUserID: targetUserID,
            state: state,
            requestedByUserID: requestedByUserID,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalUserBlock(
        targetUserID: UUID = UUID(),
        targetHandle: String? = nil,
        isBlocked: Bool = true,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalUserBlockPayload()
        inner.targetUserID = targetUserID.wireBytes
        if let targetHandle { inner.targetHandle = targetHandle }
        inner.isBlocked = isBlocked
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.userBlock = inner
        return payload
    }

    static func personalUserBlockData(
        targetUserID: UUID = UUID(),
        targetHandle: String? = nil,
        isBlocked: Bool = true,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalUserBlock(
            targetUserID: targetUserID,
            targetHandle: targetHandle,
            isBlocked: isBlocked,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalGroupCreated(
        roomID: UUID = UUID(),
        ownerUserID: UUID = UUID(),
        title: String = "Group",
        capacityClass: IMGroupCapacityClass = .standard,
        membershipRevision: UInt64 = 1,
        createdAtMs: Int64 = 1_750_000_000_000,
        snapshotViewer: IMSnapshotViewerMembership? = nil
    ) -> IMPersonalSyncPayload {
        var inner = IMGroupCreatedPayload()
        inner.roomID = roomID.wireBytes
        inner.ownerUserID = ownerUserID.wireBytes
        inner.title = title
        inner.capacityClass = capacityClass
        inner.membershipRevision = membershipRevision
        inner.createdAtMs = createdAtMs
        if let snapshotViewer { inner.snapshotViewer = snapshotViewer }
        var payload = IMPersonalSyncPayload()
        payload.groupCreated = inner
        return payload
    }

    static func personalGroupCreatedData(
        roomID: UUID = UUID(),
        ownerUserID: UUID = UUID(),
        title: String = "Group",
        capacityClass: IMGroupCapacityClass = .standard,
        membershipRevision: UInt64 = 1,
        createdAtMs: Int64 = 1_750_000_000_000,
        snapshotViewer: IMSnapshotViewerMembership? = nil
    ) throws -> Data {
        try personalGroupCreated(
            roomID: roomID,
            ownerUserID: ownerUserID,
            title: title,
            capacityClass: capacityClass,
            membershipRevision: membershipRevision,
            createdAtMs: createdAtMs,
            snapshotViewer: snapshotViewer
        ).serializedDeterministicData()
    }

    static func personalMembershipChanged(
        roomID: UUID = UUID(),
        action: IMMembershipChangeAction = .add,
        targetUserID: UUID = UUID(),
        membershipRevision: UInt64 = 1,
        ownerUserID: UUID = UUID(),
        title: String = "Group",
        capacityClass: IMGroupCapacityClass = .standard,
        createdAtMs: Int64 = 1_750_000_000_000,
        roomSequence: UInt64? = nil,
        actorUserID: UUID? = nil,
        serverCreatedAtMs: Int64? = nil,
        snapshotViewer: IMSnapshotViewerMembership? = nil
    ) -> IMPersonalSyncPayload {
        var inner = IMGroupMembershipChangedPayload()
        inner.roomID = roomID.wireBytes
        inner.action = action
        inner.targetUserID = targetUserID.wireBytes
        inner.membershipRevision = membershipRevision
        inner.ownerUserID = ownerUserID.wireBytes
        inner.title = title
        inner.capacityClass = capacityClass
        inner.createdAtMs = createdAtMs
        if let roomSequence { inner.roomSequence = roomSequence }
        if let actorUserID { inner.actorUserID = actorUserID.wireBytes }
        if let serverCreatedAtMs { inner.serverCreatedAtMs = serverCreatedAtMs }
        if let snapshotViewer { inner.snapshotViewer = snapshotViewer }
        var payload = IMPersonalSyncPayload()
        payload.membershipChanged = inner
        return payload
    }

    static func personalMembershipChangedData(
        roomID: UUID = UUID(),
        action: IMMembershipChangeAction = .add,
        targetUserID: UUID = UUID(),
        membershipRevision: UInt64 = 1,
        ownerUserID: UUID = UUID(),
        title: String = "Group",
        capacityClass: IMGroupCapacityClass = .standard,
        createdAtMs: Int64 = 1_750_000_000_000,
        roomSequence: UInt64? = nil,
        actorUserID: UUID? = nil,
        serverCreatedAtMs: Int64? = nil,
        snapshotViewer: IMSnapshotViewerMembership? = nil
    ) throws -> Data {
        try personalMembershipChanged(
            roomID: roomID,
            action: action,
            targetUserID: targetUserID,
            membershipRevision: membershipRevision,
            ownerUserID: ownerUserID,
            title: title,
            capacityClass: capacityClass,
            createdAtMs: createdAtMs,
            roomSequence: roomSequence,
            actorUserID: actorUserID,
            serverCreatedAtMs: serverCreatedAtMs,
            snapshotViewer: snapshotViewer
        ).serializedDeterministicData()
    }

    static func personalRoomHead(
        roomID: UUID = UUID(),
        roomSequence: UInt64 = 1,
        membershipRevision: UInt64 = 1,
        messageID: UUID? = nil,
        senderUserID: UUID? = nil,
        isMention: Bool? = nil
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalRoomHeadPayload()
        inner.roomID = roomID.wireBytes
        inner.roomSequence = roomSequence
        inner.membershipRevision = membershipRevision
        if let messageID { inner.messageID = messageID.wireBytes }
        if let senderUserID { inner.senderUserID = senderUserID.wireBytes }
        if let isMention { inner.isMention = isMention }
        var payload = IMPersonalSyncPayload()
        payload.roomHead = inner
        return payload
    }

    static func personalRoomHeadData(
        roomID: UUID = UUID(),
        roomSequence: UInt64 = 1,
        membershipRevision: UInt64 = 1,
        messageID: UUID? = nil,
        senderUserID: UUID? = nil,
        isMention: Bool? = nil
    ) throws -> Data {
        try personalRoomHead(
            roomID: roomID,
            roomSequence: roomSequence,
            membershipRevision: membershipRevision,
            messageID: messageID,
            senderUserID: senderUserID,
            isMention: isMention
        ).serializedDeterministicData()
    }

    static func personalOwnReadWatermark(
        roomID: UUID = UUID(),
        readThroughRoomSequence: UInt64 = 1,
        recordedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalOwnReadWatermarkPayload()
        inner.roomID = roomID.wireBytes
        inner.readThroughRoomSequence = readThroughRoomSequence
        inner.recordedAtMs = recordedAtMs
        var payload = IMPersonalSyncPayload()
        payload.ownReadWatermark = inner
        return payload
    }

    static func personalOwnReadWatermarkData(
        roomID: UUID = UUID(),
        readThroughRoomSequence: UInt64 = 1,
        recordedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalOwnReadWatermark(
            roomID: roomID,
            readThroughRoomSequence: readThroughRoomSequence,
            recordedAtMs: recordedAtMs
        ).serializedDeterministicData()
    }

    static func personalDirectReadReceipt(
        roomID: UUID = UUID(),
        readerUserID: UUID = UUID(),
        readThroughRoomSequence: UInt64 = 1,
        recordedAtMs: Int64 = 1_750_000_000_000,
        isVisible: Bool = true,
        readerPreferenceRevision: UInt64 = 1,
        viewerPreferenceRevision: UInt64 = 1
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalDirectReadReceiptPayload()
        inner.roomID = roomID.wireBytes
        inner.readerUserID = readerUserID.wireBytes
        inner.readThroughRoomSequence = readThroughRoomSequence
        inner.recordedAtMs = recordedAtMs
        inner.isVisible = isVisible
        inner.readerPreferenceRevision = readerPreferenceRevision
        inner.viewerPreferenceRevision = viewerPreferenceRevision
        var payload = IMPersonalSyncPayload()
        payload.directReadReceipt = inner
        return payload
    }

    static func personalDirectReadReceiptData(
        roomID: UUID = UUID(),
        readerUserID: UUID = UUID(),
        readThroughRoomSequence: UInt64 = 1,
        recordedAtMs: Int64 = 1_750_000_000_000,
        isVisible: Bool = true,
        readerPreferenceRevision: UInt64 = 1,
        viewerPreferenceRevision: UInt64 = 1
    ) throws -> Data {
        try personalDirectReadReceipt(
            roomID: roomID,
            readerUserID: readerUserID,
            readThroughRoomSequence: readThroughRoomSequence,
            recordedAtMs: recordedAtMs,
            isVisible: isVisible,
            readerPreferenceRevision: readerPreferenceRevision,
            viewerPreferenceRevision: viewerPreferenceRevision
        ).serializedDeterministicData()
    }

    static func personalDirectReadReceiptCandidate(
        roomID: UUID = UUID(),
        readerUserID: UUID = UUID(),
        readThroughRoomSequence: UInt64 = 1,
        recordedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMDirectReadReceiptCandidatePayload()
        inner.roomID = roomID.wireBytes
        inner.readerUserID = readerUserID.wireBytes
        inner.readThroughRoomSequence = readThroughRoomSequence
        inner.recordedAtMs = recordedAtMs
        var payload = IMPersonalSyncPayload()
        payload.directReadReceiptCandidate = inner
        return payload
    }

    static func personalDirectReadReceiptCandidateData(
        roomID: UUID = UUID(),
        readerUserID: UUID = UUID(),
        readThroughRoomSequence: UInt64 = 1,
        recordedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalDirectReadReceiptCandidate(
            roomID: roomID,
            readerUserID: readerUserID,
            readThroughRoomSequence: readThroughRoomSequence,
            recordedAtMs: recordedAtMs
        ).serializedDeterministicData()
    }

    static func personalReadReceiptPreferences(
        preferenceRevision: UInt64 = 1,
        allowsDirectReadReceipts: Bool = true,
        allowsGroupReadReceipts: Bool = true,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalReadReceiptPreferencesPayload()
        inner.preferenceRevision = preferenceRevision
        inner.allowsDirectReadReceipts = allowsDirectReadReceipts
        inner.allowsGroupReadReceipts = allowsGroupReadReceipts
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.readReceiptPreferences = inner
        return payload
    }

    static func personalReadReceiptPreferencesData(
        preferenceRevision: UInt64 = 1,
        allowsDirectReadReceipts: Bool = true,
        allowsGroupReadReceipts: Bool = true,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalReadReceiptPreferences(
            preferenceRevision: preferenceRevision,
            allowsDirectReadReceipts: allowsDirectReadReceipts,
            allowsGroupReadReceipts: allowsGroupReadReceipts,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalLiveActivityPreferences(
        allowsOnlinePresence: Bool = true,
        allowsTypingIndicators: Bool = true,
        revision: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalLiveActivityPreferencesPayload()
        inner.allowsOnlinePresence = allowsOnlinePresence
        inner.allowsTypingIndicators = allowsTypingIndicators
        inner.revision = revision
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.liveActivityPreferences = inner
        return payload
    }

    static func personalLiveActivityPreferencesData(
        allowsOnlinePresence: Bool = true,
        allowsTypingIndicators: Bool = true,
        revision: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalLiveActivityPreferences(
            allowsOnlinePresence: allowsOnlinePresence,
            allowsTypingIndicators: allowsTypingIndicators,
            revision: revision,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalDirectRoomProfile(
        roomID: UUID = UUID(),
        targetUserID: UUID = UUID(),
        publicHandle: String = "target",
        displayName: String = "Target",
        accountKind: IMAccountDisplayKind = .regular,
        revision: UInt64 = 1,
        roomCreatedAtMs: Int64 = 1_750_000_000_000,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalDirectRoomProfilePayload()
        inner.roomID = roomID.wireBytes
        inner.targetUserID = targetUserID.wireBytes
        inner.publicHandle = publicHandle
        inner.displayName = displayName
        inner.accountKind = accountKind
        inner.revision = revision
        inner.roomCreatedAtMs = roomCreatedAtMs
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.directRoomProfile = inner
        return payload
    }

    static func personalDirectRoomProfileData(
        roomID: UUID = UUID(),
        targetUserID: UUID = UUID(),
        publicHandle: String = "target",
        displayName: String = "Target",
        accountKind: IMAccountDisplayKind = .regular,
        revision: UInt64 = 1,
        roomCreatedAtMs: Int64 = 1_750_000_000_000,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalDirectRoomProfile(
            roomID: roomID,
            targetUserID: targetUserID,
            publicHandle: publicHandle,
            displayName: displayName,
            accountKind: accountKind,
            revision: revision,
            roomCreatedAtMs: roomCreatedAtMs,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalProfileInvalidation(
        userID: UUID = UUID(),
        minimumProfileRevision: UInt64 = 1,
        profileState: IMProfileVisibilityState = .active
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalProfileInvalidationPayload()
        inner.userID = userID.wireBytes
        inner.minimumProfileRevision = minimumProfileRevision
        inner.profileState = profileState
        var payload = IMPersonalSyncPayload()
        payload.profileInvalidation = inner
        return payload
    }

    static func personalProfileInvalidationData(
        userID: UUID = UUID(),
        minimumProfileRevision: UInt64 = 1,
        profileState: IMProfileVisibilityState = .active
    ) throws -> Data {
        try personalProfileInvalidation(
            userID: userID,
            minimumProfileRevision: minimumProfileRevision,
            profileState: profileState
        ).serializedDeterministicData()
    }

    static func personalDirectSendingCapability(
        roomID: UUID = UUID(),
        canSend: Bool = true,
        stateVersion: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalDirectSendingCapabilityPayload()
        inner.roomID = roomID.wireBytes
        inner.canSend = canSend
        inner.stateVersion = stateVersion
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.directSendingCapability = inner
        return payload
    }

    static func personalDirectSendingCapabilityData(
        roomID: UUID = UUID(),
        canSend: Bool = true,
        stateVersion: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalDirectSendingCapability(
            roomID: roomID,
            canSend: canSend,
            stateVersion: stateVersion,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalConversationState(
        roomID: UUID = UUID(),
        isPinned: Bool = false,
        isArchived: Bool = false,
        muteUntilMs: Int64 = 0,
        revision: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalConversationStatePayload()
        inner.roomID = roomID.wireBytes
        inner.isPinned = isPinned
        inner.isArchived = isArchived
        inner.muteUntilMs = muteUntilMs
        inner.revision = revision
        inner.updatedAtMs = updatedAtMs
        var payload = IMPersonalSyncPayload()
        payload.conversationState = inner
        return payload
    }

    static func personalConversationStateData(
        roomID: UUID = UUID(),
        isPinned: Bool = false,
        isArchived: Bool = false,
        muteUntilMs: Int64 = 0,
        revision: UInt64 = 1,
        updatedAtMs: Int64 = 1_750_000_000_000
    ) throws -> Data {
        try personalConversationState(
            roomID: roomID,
            isPinned: isPinned,
            isArchived: isArchived,
            muteUntilMs: muteUntilMs,
            revision: revision,
            updatedAtMs: updatedAtMs
        ).serializedDeterministicData()
    }

    static func personalContactAlias(
        targetUserID: UUID = UUID(),
        revision: UInt64 = 1
    ) -> IMPersonalSyncPayload {
        var inner = IMPersonalContactAliasInvalidationPayload()
        inner.targetUserID = targetUserID.wireBytes
        inner.revision = revision
        var payload = IMPersonalSyncPayload()
        payload.contactAlias = inner
        return payload
    }

    static func personalContactAliasData(
        targetUserID: UUID = UUID(),
        revision: UInt64 = 1
    ) throws -> Data {
        try personalContactAlias(
            targetUserID: targetUserID,
            revision: revision
        ).serializedDeterministicData()
    }

    static func favoriteSnapshot(
        id: UUID = UUID(),
        sourceRoomID: UUID = UUID(),
        sourceMessageID: UUID = UUID(),
        sourceRevision: UInt64 = 1,
        senderName: String = "Sender",
        sourceName: String = "Source",
        text: String = "fav",
        messageTimeMs: Int64 = 1_750_000_000_000,
        savedAtMs: Int64 = 1_750_000_000_000
    ) -> IMFavoriteSnapshotPayload {
        var snapshot = IMFavoriteSnapshotPayload()
        snapshot.id = id.wireBytes
        snapshot.sourceRoomID = sourceRoomID.wireBytes
        snapshot.sourceMessageID = sourceMessageID.wireBytes
        snapshot.sourceRevision = sourceRevision
        snapshot.senderName = senderName
        snapshot.sourceName = sourceName
        snapshot.text = text
        snapshot.messageTimeMs = messageTimeMs
        snapshot.savedAtMs = savedAtMs
        return snapshot
    }
}
