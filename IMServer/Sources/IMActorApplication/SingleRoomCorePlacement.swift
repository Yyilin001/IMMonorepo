import IMActorContracts
import IMCore

/// The caller supplies per-shard durable writer epochs after acquiring exclusive Core
/// admission. Room activation and eviction still belong to the existing Host.
struct SingleRoomCorePlacement: RoomActorPlacementRouting {
    let authoritiesByShard: [String: RoomActorPlacementGrant]
    let qualificationsByShard: [String: ActorServiceQualification]

    var allowedShards: Set<String> { Set(authoritiesByShard.keys) }
    var sharedAdmissionQualification: ActorServiceQualification? {
        guard let first = qualificationsByShard.values.first else { return nil }
        return qualificationsByShard.values.allSatisfy { $0 === first } ? first : nil
    }

    init(
        authoritiesByShard: [String: RoomActorPlacementGrant],
        qualificationsByShard: [String: ActorServiceQualification]
    ) throws {
        guard !authoritiesByShard.isEmpty,
              Set(authoritiesByShard.keys) == Set(qualificationsByShard.keys)
        else {
            throw ActorContractError.invalidConfiguration("mismatched room shard placement grants and qualifications")
        }
        self.authoritiesByShard = authoritiesByShard
        self.qualificationsByShard = qualificationsByShard
    }

    init(
        authoritiesByShard: [String: RoomActorPlacementGrant],
        qualification: ActorServiceQualification
    ) throws {
        try self.init(
            authoritiesByShard: authoritiesByShard,
            qualificationsByShard: Dictionary(uniqueKeysWithValues: authoritiesByShard.keys.map { ($0, qualification) })
        )
    }

    init(
        host: ActorHostIdentity,
        shardEpochs: [String: UInt64],
        qualificationsByShard: [String: ActorServiceQualification]
    ) throws {
        guard !shardEpochs.isEmpty,
              Set(shardEpochs.keys) == Set(qualificationsByShard.keys)
        else {
            throw ActorContractError.invalidConfiguration("mismatched room shard epochs and qualifications")
        }
        var grants: [String: RoomActorPlacementGrant] = [:]
        grants.reserveCapacity(shardEpochs.count)
        for (shardID, epoch) in shardEpochs {
            grants[shardID] = try RoomActorPlacementGrant(host: host, epoch: epoch)
        }
        self.authoritiesByShard = grants
        self.qualificationsByShard = qualificationsByShard
    }

    init(
        host: ActorHostIdentity,
        shardEpochs: [String: UInt64],
        qualification: ActorServiceQualification
    ) throws {
        try self.init(
            host: host,
            shardEpochs: shardEpochs,
            qualificationsByShard: Dictionary(uniqueKeysWithValues: shardEpochs.keys.map { ($0, qualification) })
        )
    }

    init(
        authority: RoomActorPlacementGrant,
        allowedShards: Set<String>,
        qualification: ActorServiceQualification
    ) {
        var grants: [String: RoomActorPlacementGrant] = [:]
        grants.reserveCapacity(allowedShards.count)
        var qualifications: [String: ActorServiceQualification] = [:]
        qualifications.reserveCapacity(allowedShards.count)
        for shard in allowedShards {
            grants[shard] = authority
            qualifications[shard] = qualification
        }
        self.authoritiesByShard = grants
        self.qualificationsByShard = qualifications
    }

    func grant(roomID: RoomID, owner: RoomDataOwner) throws -> RoomActorPlacementGrant {
        guard let authority = authoritiesByShard[owner.shardID],
              let qualification = qualificationsByShard[owner.shardID],
              qualification.snapshot() != nil
        else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        return authority
    }

    func admission(for token: RoomActivationToken) throws -> @Sendable () -> Bool {
        guard let authority = authoritiesByShard[token.owner.shardID],
              let qualification = qualificationsByShard[token.owner.shardID],
              authority.matches(token)
        else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        return { qualification.snapshot() != nil }
    }
}
