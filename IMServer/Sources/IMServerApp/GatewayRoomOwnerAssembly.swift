import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorApplication
import IMServer
import IMServerInfrastructure

/// Ingress nodes have no room writer. A hosting node owns the room resources and forwarding executor for each hosted shard.
struct GatewayRoomOwnerAssembly {
    struct Hosted {
        let resources: RoomServerOwnerResources
        let forwardPair: ActorForwardPairDomainExecutor
    }
    let actorConfiguration: RoomActorApplicationConfiguration
    let shard: String
    let hostedByShard: [String: Hosted]

    var hosted: Hosted? {
        hostedByShard[shard] ?? hostedByShard.keys.sorted().first.flatMap { hostedByShard[$0] }
    }

    static func build(
        configuration: GatewayRuntimeConfiguration,
        actorConfiguration: RoomActorApplicationConfiguration,
        topology: GatewayDatabaseTopology,
        userShardProjectionDelivery: PostgresUserShardProjectionDelivery,
        databaseWorkAdmission: DatabaseWorkAdmissionController,
        directSendPolicyCache: DirectSendPolicyCache,
        directRoomLogAppendStageMetrics: DirectRoomLogAppendStageMetrics
    ) throws -> Self {
        let controlDatabase = topology.database
        let directSendControlPool = topology.directSendControlPool
        let sortedAllowed = actorConfiguration.allowedShards.sorted()
        let primaryShard = sortedAllowed.first ?? configuration.fixedStorage.room.shardID
        if actorConfiguration.isSingleCoreIngress {
            return .init(actorConfiguration: actorConfiguration, shard: primaryShard, hostedByShard: [:])
        }
        let durableSchedulingConfiguration = configuration.durableSendSchedulingConfiguration()
        let membershipIdentities = PostgresMembershipIdentitySnapshotValidator(database: controlDatabase)
        let invitationIdentities = PostgresGroupInvitationIdentityReader(database: controlDatabase)
        var hostedByShard: [String: Hosted] = [:]
        for hostedShardID in sortedAllowed {
            guard let shardStorage = configuration.fixedStorage.roomsByID[hostedShardID],
                  let sendDatabase = topology.roomMessageWriteDatabase(for: shardStorage) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let shardDatabase = topology.roomDatabase(for: shardStorage, preferredRole: .foreground)
            let initializationDatabase = topology.roomInitializationDatabase(for: shardStorage)
            let write = PostgresRoomWriteStore(database: shardDatabase,
                strangerMessagePolicy: configuration.strangerMessagePolicy,
                contentReviewMode: configuration.contentReviewMode,
                directSendPolicyCache: directSendPolicyCache,
                appendStageMetrics: directRoomLogAppendStageMetrics)
                .usingControlDatabase(directSendControlPool.database)
            let resourcesForOwner = try RoomServerOwnerResources(database: shardDatabase,
                initializationDatabase: initializationDatabase,
                sendDatabase: sendDatabase, writes: write,
                membershipIdentities: membershipIdentities, invitationIdentities: invitationIdentities,
                invitationSecretIssuer: configuration.groupInviteSecretIssuer,
                receiptProjectionDelivery: userShardProjectionDelivery,
                capacityProfile: configuration.capacityProfile, messageLimits: configuration.messageLimits,
                maximumEditBytes: configuration.messageLimits.maxUTF8Bytes,
                contentReviewMode: configuration.contentReviewMode,
                queryBatchConfiguration: .init(),
                receiptBatchConfiguration: .init(maximumBatchSize: configuration.readReceiptBatchSize,
                    maximumDelay: .milliseconds(configuration.readReceiptBatchMaximumDelayMilliseconds),
                    maximumInFlightBatches: configuration.readReceiptBatchMaximumInFlightBatches,
                    maximumPendingRequests: configuration.readReceiptBatchMaximumPendingRequests),
                databaseWorkAdmission: databaseWorkAdmission,
                committedMessageObserver: nil,
                maximumActiveRooms: actorConfiguration.runtime.maximumActiveRooms,
                maximumRoomSubscriptionBindings: actorConfiguration.runtime.maximumActiveRooms * actorConfiguration.realtimePeers.count,
                durableSendSchedulingConfiguration: durableSchedulingConfiguration)
            let forwardPair = ActorForwardPairDomainExecutor(database: shardDatabase, write: write,
                capacityProfile: configuration.capacityProfile, limits: configuration.messageLimits,
                databaseWorkAdmission: databaseWorkAdmission)
            hostedByShard[hostedShardID] = .init(resources: resourcesForOwner, forwardPair: forwardPair)
        }
        return .init(actorConfiguration: actorConfiguration, shard: primaryShard, hostedByShard: hostedByShard)
    }
}
