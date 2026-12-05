@testable import IMServerApplication
@testable import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMActorContracts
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
