/// 有界调度配置。默认值只是工程起始上限，并不代表生产容量承诺；
/// 运维人员可在测量后下调。
public struct RoomRuntimeConfiguration: Equatable, Sendable {
    public let maximumActiveRooms: Int
    public let maximumConcurrentRestores: Int
    public let maximumActivationWaitersPerRoom: Int
    public let maximumPendingActivations: Int
    public let maximumActivationWaitersPerHost: Int
    public let maximumConcurrentResolutions: Int
    public let maximumQueuedCommandsPerRoom: Int
    public let maximumQueuedBytesPerRoom: Int
    public let maximumQueuedCommandsPerHost: Int
    public let maximumQueuedBytesPerHost: Int
    public let maximumRequestBytes: Int
    public let maximumCommandsPerTurn: Int
    public let maximumBytesPerTurn: Int
    public let maximumConcurrentReservations: Int
    public let maximumSessionOpenAttempts: Int
    public let transactionTimeout: ActorMilliseconds
    public let callTimeout: ActorMilliseconds
    public let batchWait: ActorMilliseconds
    /// Durable sends normally batch only work already queued. The windowed
    /// mode remains available for controlled comparisons, without extra queues.
    public let durableSendCollectionWindowEnabled: Bool
    public let idleTimeout: ActorMilliseconds
    /// Optional idle passivation threshold for rooms that still have passive online
    /// subscribers but zero recent turn/write activity. `nil` keeps subscribed rooms pinned.
    public let idleEvictSubscribedAfter: ActorMilliseconds?
    public let drainTimeout: ActorMilliseconds
    public let reservationTimeout: ActorMilliseconds

    public init(
        maximumActiveRooms: Int = 10_000,
        maximumConcurrentRestores: Int = 32,
        maximumActivationWaitersPerRoom: Int = 256,
        maximumPendingActivations: Int = 1_024,
        maximumActivationWaitersPerHost: Int = 16_384,
        maximumConcurrentResolutions: Int = 128,
        maximumQueuedCommandsPerRoom: Int = 256,
        maximumQueuedBytesPerRoom: Int = 4 * 1_024 * 1_024,
        maximumQueuedCommandsPerHost: Int = 32_768,
        maximumQueuedBytesPerHost: Int = 128 * 1_024 * 1_024,
        maximumRequestBytes: Int = 1_024 * 1_024,
        maximumCommandsPerTurn: Int = 64,
        maximumBytesPerTurn: Int = 4 * 1_024 * 1_024,
        maximumConcurrentReservations: Int = 128,
        maximumSessionOpenAttempts: Int = 3,
        transactionTimeoutMilliseconds: Int64 = 10_000,
        callTimeoutMilliseconds: Int64 = 30_000,
        batchWaitMilliseconds: Int64 = 2,
        durableSendCollectionWindowEnabled: Bool = false,
        idleTimeoutMilliseconds: Int64 = 300_000,
        idleEvictSubscribedAfterMilliseconds: Int64? = nil,
        drainTimeoutMilliseconds: Int64 = 60_000,
        reservationTimeoutMilliseconds: Int64 = 15_000
    ) throws {
        let limits = [
            ("maximumActiveRooms", maximumActiveRooms),
            ("maximumConcurrentRestores", maximumConcurrentRestores),
            ("maximumActivationWaitersPerRoom", maximumActivationWaitersPerRoom),
            ("maximumPendingActivations", maximumPendingActivations),
            ("maximumActivationWaitersPerHost", maximumActivationWaitersPerHost),
            ("maximumConcurrentResolutions", maximumConcurrentResolutions),
            ("maximumQueuedCommandsPerRoom", maximumQueuedCommandsPerRoom),
            ("maximumQueuedBytesPerRoom", maximumQueuedBytesPerRoom),
            ("maximumQueuedCommandsPerHost", maximumQueuedCommandsPerHost),
            ("maximumQueuedBytesPerHost", maximumQueuedBytesPerHost),
            ("maximumRequestBytes", maximumRequestBytes),
            ("maximumCommandsPerTurn", maximumCommandsPerTurn),
            ("maximumBytesPerTurn", maximumBytesPerTurn),
            ("maximumConcurrentReservations", maximumConcurrentReservations),
            ("maximumSessionOpenAttempts", maximumSessionOpenAttempts),
        ]
        for (name, value) in limits where value <= 0 {
            throw ActorContractError.invalidConfiguration(name)
        }
        guard maximumConcurrentRestores <= maximumActiveRooms,
              maximumConcurrentRestores <= maximumPendingActivations,
              maximumPendingActivations <= maximumActivationWaitersPerHost,
              maximumActivationWaitersPerRoom <= maximumActivationWaitersPerHost,
              maximumConcurrentResolutions <= maximumActivationWaitersPerHost,
              maximumQueuedCommandsPerRoom <= maximumQueuedCommandsPerHost,
              maximumQueuedBytesPerRoom <= maximumQueuedBytesPerHost,
              maximumRequestBytes <= maximumQueuedBytesPerRoom,
              maximumRequestBytes <= maximumBytesPerTurn,
              maximumCommandsPerTurn <= maximumQueuedCommandsPerRoom,
              maximumBytesPerTurn <= maximumQueuedBytesPerRoom,
              maximumConcurrentReservations <= maximumActiveRooms,
              maximumSessionOpenAttempts <= 16
        else { throw ActorContractError.invalidConfiguration("capacityRelationships") }

        let transaction = try ActorMilliseconds(transactionTimeoutMilliseconds)
        let call = try ActorMilliseconds(callTimeoutMilliseconds)
        let batch = try ActorMilliseconds(batchWaitMilliseconds)
        let idle = try ActorMilliseconds(idleTimeoutMilliseconds)
        let idleSubscribed = try idleEvictSubscribedAfterMilliseconds.map { try ActorMilliseconds($0) }
        let drain = try ActorMilliseconds(drainTimeoutMilliseconds)
        let reservation = try ActorMilliseconds(reservationTimeoutMilliseconds)
        guard batch < transaction, transaction <= call,
              transaction <= reservation, reservation <= call, call <= drain
        else { throw ActorContractError.invalidConfiguration("timeRelationships") }

        self.maximumActiveRooms = maximumActiveRooms
        self.maximumConcurrentRestores = maximumConcurrentRestores
        self.maximumActivationWaitersPerRoom = maximumActivationWaitersPerRoom
        self.maximumPendingActivations = maximumPendingActivations
        self.maximumActivationWaitersPerHost = maximumActivationWaitersPerHost
        self.maximumConcurrentResolutions = maximumConcurrentResolutions
        self.maximumQueuedCommandsPerRoom = maximumQueuedCommandsPerRoom
        self.maximumQueuedBytesPerRoom = maximumQueuedBytesPerRoom
        self.maximumQueuedCommandsPerHost = maximumQueuedCommandsPerHost
        self.maximumQueuedBytesPerHost = maximumQueuedBytesPerHost
        self.maximumRequestBytes = maximumRequestBytes
        self.maximumCommandsPerTurn = maximumCommandsPerTurn
        self.maximumBytesPerTurn = maximumBytesPerTurn
        self.maximumConcurrentReservations = maximumConcurrentReservations
        self.maximumSessionOpenAttempts = maximumSessionOpenAttempts
        self.transactionTimeout = transaction
        self.callTimeout = call
        self.batchWait = batch
        self.durableSendCollectionWindowEnabled = durableSendCollectionWindowEnabled
        self.idleTimeout = idle
        self.idleEvictSubscribedAfter = idleSubscribed
        self.drainTimeout = drain
        self.reservationTimeout = reservation
    }
}
