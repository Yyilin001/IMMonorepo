import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorApplication
import IMServer
import IMServerInfrastructure

/// Ingress nodes have no room writer. A hosting node owns the room resources and forwarding executor together.
struct GatewayRoomOwnerAssembly {
    struct Hosted {
        let resources: RoomServerOwnerResources
        let forwardPair: ActorForwardPairDomainExecutor
    }
    let actorConfiguration: RoomActorApplicationConfiguration
    let shard: String
    let hosted: Hosted?

    static func build(
        configuration: GatewayRuntimeConfiguration,
        actorConfiguration: RoomActorApplicationConfiguration,
        topology: GatewayDatabaseTopology,
        userShardProjectionDelivery: PostgresUserShardProjectionDelivery,
        databaseWorkAdmission: DatabaseWorkAdmissionController,
        directSendPolicyCache: DirectSendPolicyCache,
        directRoomLogAppendStageMetrics: DirectRoomLogAppendStageMetrics
    ) throws -> Self {
        let database = topology.database
        let directSendControlPool = topology.directSendControlPool
        let storage = configuration.fixedStorage.room
        let shard = storage.shardID
        if actorConfiguration.isSingleCoreIngress {
            return .init(actorConfiguration: actorConfiguration, shard: shard, hosted: nil)
        }
        guard let sendDatabase = topology.messageWriteDatabase else { throw RoomWriteStoreError.corruptPersistenceState }
        let durableSchedulingConfiguration = configuration.durableSendSchedulingConfiguration()
        let membershipIdentities = PostgresMembershipIdentitySnapshotValidator(database: database)
        let invitationIdentities = PostgresGroupInvitationIdentityReader(database: database)
        let write = PostgresRoomWriteStore(database: database,
            strangerMessagePolicy: configuration.strangerMessagePolicy,
            contentReviewMode: configuration.contentReviewMode,
            directSendPolicyCache: directSendPolicyCache,
            appendStageMetrics: directRoomLogAppendStageMetrics)
            .usingControlDatabase(directSendControlPool.database)
        let resourcesForOwner = try RoomServerOwnerResources(database: database, initializationDatabase: topology.initializationControlDatabase,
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
        let forwardPair = ActorForwardPairDomainExecutor(database: database, write: write,
            capacityProfile: configuration.capacityProfile, limits: configuration.messageLimits,
            databaseWorkAdmission: databaseWorkAdmission)
        return .init(actorConfiguration: actorConfiguration, shard: shard, hosted: .init(resources: resourcesForOwner, forwardPair: forwardPair))
    }
}
