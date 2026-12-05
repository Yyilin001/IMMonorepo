/// Fixed Directory observations; caller waits do not imply physical RPC/SQL ownership.
/// Cold caller wait and shared actual resolution overlap and must not be added.
public struct RoomTransportCallMetricsSnapshot: Equatable, Sendable {
    public var localSendDispatches: UInt64 = 0
    public var remoteSendDispatches: UInt64 = 0
    public var remoteMessageBatches: UInt64 = 0
    public var remoteBatchedMessages: UInt64 = 0
    public var unsentMessageSubmits: UInt64 = 0
    public var unsentMessageRecoveries: UInt64 = 0
    public var sendWindowOccupancy: [String: UInt64] = [:]
    public var messageCreditWaits: [String: UInt64] = [:]
    public var rpcAdmissionRejections: [String: UInt64] = [:]
    public let roomInvocations: UInt64
    public let recoveryStages: [RoomTransportRecoveryStage: RoomTransportRecoveryStageSnapshot]
    public let batchCallerTimeouts: UInt64
    public let batchCallerCancellations: UInt64
    public let batchRejectedGlobal: UInt64
    public let batchRejectedPeer: UInt64

    public init(
                roomInvocations: UInt64 = 0,
                recoveryStages: [RoomTransportRecoveryStage: RoomTransportRecoveryStageSnapshot] = [:],
                batchCallerTimeouts: UInt64 = 0, batchCallerCancellations: UInt64 = 0,
                batchRejectedGlobal: UInt64 = 0, batchRejectedPeer: UInt64 = 0) {
        self.roomInvocations = roomInvocations
        self.recoveryStages = Dictionary(uniqueKeysWithValues: RoomTransportRecoveryStage.allCases.map {
            ($0, recoveryStages[$0] ?? .init())
        })
        self.batchCallerTimeouts = batchCallerTimeouts
        self.batchCallerCancellations = batchCallerCancellations
        self.batchRejectedGlobal = batchRejectedGlobal
        self.batchRejectedPeer = batchRejectedPeer
    }
}

public struct RoomActivationHostSnapshot: Equatable, Sendable {
    public let accepting: Bool
    public let activeRooms: Int
    public let executingRooms: Int
    public let idleSubscriptionRooms: Int
    public let pendingRooms: Int
    public let activationWaiters: Int
    public let restoringRooms: Int
    public let retiringRooms: Int
    public let completedIdleRetirements: UInt64

    package init(accepting: Bool, activeRooms: Int, pendingRooms: Int, activationWaiters: Int, restoringRooms: Int, retiringRooms: Int,
                 completedIdleRetirements: UInt64 = 0, executingRooms: Int = 0, idleSubscriptionRooms: Int = 0) {
        self.executingRooms = executingRooms
        self.idleSubscriptionRooms = idleSubscriptionRooms
        self.accepting = accepting
        self.activeRooms = activeRooms
        self.pendingRooms = pendingRooms
        self.activationWaiters = activationWaiters
        self.restoringRooms = restoringRooms
        self.retiringRooms = retiringRooms
        self.completedIdleRetirements = completedIdleRetirements
    }
}

public struct RoomCommandBudgetSnapshot: Equatable, Sendable {
    public let commandCount: Int
    public let byteCount: Int
    public let roomCount: Int
    public let reservationCount: Int
    public let peakCommandCount: Int
    public let peakByteCount: Int

    package init(commandCount: Int, byteCount: Int, roomCount: Int, reservationCount: Int, peakCommandCount: Int, peakByteCount: Int) {
        self.commandCount = commandCount
        self.byteCount = byteCount
        self.roomCount = roomCount
        self.reservationCount = reservationCount
        self.peakCommandCount = peakCommandCount
        self.peakByteCount = peakByteCount
    }
}

/// 有界的进程内观测数据。不导出房间、宿主或操作标识；
/// 各组件样本也不构成事务一致的快照。
public struct RoomMembershipMetricsSnapshot: Equatable, Sendable {
    public let revision: UInt64?
    public let confirmed: Bool
    public let configuredHosts: Int
    public let healthyHosts: Int
    public let realtimeRevision: UInt64?
    public let realtimeQualified: Bool?
    public init(revision: UInt64?, confirmed: Bool, configuredHosts: Int, healthyHosts: Int,
                realtimeRevision: UInt64? = nil, realtimeQualified: Bool? = nil) {
        self.revision = revision; self.confirmed = confirmed
        self.configuredHosts = configuredHosts; self.healthyHosts = healthyHosts
        self.realtimeRevision = realtimeRevision; self.realtimeQualified = realtimeQualified
    }
}

public struct RoomRuntimeMetricsSnapshot: Equatable, Sendable {
    public let host: RoomActivationHostSnapshot?
    public let commands: RoomCommandBudgetSnapshot?
    public let transportCalls: RoomTransportCallMetricsSnapshot
    public let membership: RoomMembershipMetricsSnapshot?

    public init(host: RoomActivationHostSnapshot?, commands: RoomCommandBudgetSnapshot?,
                transportCalls: RoomTransportCallMetricsSnapshot = .init(),
                membership: RoomMembershipMetricsSnapshot? = nil) {
        self.host = host
        self.commands = commands
        self.transportCalls = transportCalls
        self.membership = membership
    }
}

public protocol RoomRuntimeMetricsReading: Sendable {
    func roomRuntimeMetricsSnapshot() async -> RoomRuntimeMetricsSnapshot
}
