import IMV2ServerApplication
import IMV2ServerContracts
import FluentKit
import Foundation
import IMV2ActorApplication
import IMV2Server
import IMV2ServerInfrastructure

/// Ingress nodes have no room writer. A hosting node owns the room resources and forwarding executor together.
struct GatewayRoomOwnerAssembly {
    struct Hosted {
        let resources: V2RoomServerOwnerResources
        let forwardPair: V2ActorForwardPairDomainExecutor
    }
    let actorConfiguration: V2RoomActorApplicationConfiguration
    let shard: String
    let hosted: Hosted?

    static func build(
        configuration: V2GatewayRuntimeConfiguration,
        actorConfiguration: V2RoomActorApplicationConfiguration,
        topology: GatewayDatabaseTopology,
        userShardProjectionDelivery: V2PostgresUserShardProjectionDelivery,
        databaseWorkAdmission: V2DatabaseWorkAdmissionController,
        directSendPolicyCache: V2DirectSendPolicyCache,
        directRoomLogAppendStageMetrics: V2DirectRoomLogAppendStageMetrics
    ) throws -> Self {
        let database = topology.database
        let directSendControlPool = topology.directSendControlPool
        let storage = configuration.fixedStorage.room
        let shard = storage.shardID
        if actorConfiguration.isSingleCoreIngress {
            return .init(actorConfiguration: actorConfiguration, shard: shard, hosted: nil)
        }
        guard let sendDatabase = topology.messageWriteDatabase else { throw V2RoomWriteStoreError.corruptPersistenceState }
        let durableSchedulingConfiguration = configuration.durableSendSchedulingConfiguration()
        let membershipIdentities = V2PostgresMembershipIdentitySnapshotValidator(database: database)
        let invitationIdentities = PostgresV2GroupInvitationIdentityReader(database: database)
        let write = PostgresV2RoomWriteStore(database: database,
            strangerMessagePolicy: configuration.strangerMessagePolicy,
            contentReviewMode: configuration.contentReviewMode,
            directSendPolicyCache: directSendPolicyCache,
            appendStageMetrics: directRoomLogAppendStageMetrics)
            .usingControlDatabase(directSendControlPool.database)
        let resourcesForOwner = try V2RoomServerOwnerResources(database: database, initializationDatabase: topology.initializationControlDatabase,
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
        let forwardPair = V2ActorForwardPairDomainExecutor(database: database, write: write,
            capacityProfile: configuration.capacityProfile, limits: configuration.messageLimits,
            databaseWorkAdmission: databaseWorkAdmission)
        return .init(actorConfiguration: actorConfiguration, shard: shard, hosted: .init(resources: resourcesForOwner, forwardPair: forwardPair))
    }
}
