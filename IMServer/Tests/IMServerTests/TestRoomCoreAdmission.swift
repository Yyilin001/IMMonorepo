import IMActorContracts
@testable import IMActorApplication

/// The integration fixture supplies process epochs. Routing is the production fixed-Core implementation.
/// Exclusive PostgreSQL admission and crash recovery are exercised in GatewaySingleRoomCoreAuthorityTests.
actor TestRoomCoreAdmission {
    enum Failure: Error { case alreadyRunning, wrongIdentity }

    private let hostID: ActorHostID
    private let shardID: String
    private(set) var currentHost: ActorHostIdentity?
    private var epoch: UInt64 = 0

    init(hostID: ActorHostID, shardID: String) {
        self.hostID = hostID
        self.shardID = shardID
    }

    func acquire(_ identity: ActorHostIdentity, shard: String) throws -> TestRoomCoreLease {
        guard shard == shardID, identity.hostID == hostID else { throw Failure.wrongIdentity }
        guard currentHost == nil else { throw Failure.alreadyRunning }
        let authority = try RoomActorPlacementGrant(host: identity, epoch: epoch + 1)
        let routing = SingleRoomCorePlacement(authority: authority, allowedShards: [shardID], qualification: .standalone())
        currentHost = identity
        epoch = authority.epoch
        return .init(routing: routing, admission: self)
    }

    fileprivate func release(_ routing: SingleRoomCorePlacement, after proof: RoomHostDrainProof) throws {
        guard let grant = routing.authoritiesByShard[shardID], proof.host == grant.host else {
            throw Failure.wrongIdentity
        }
        if currentHost == proof.host, epoch == grant.epoch {
            routing.qualificationsByShard[shardID]?.revoke()
            currentHost = nil
        }
    }
}

struct TestRoomCoreLease: Sendable {
    let routing: SingleRoomCorePlacement
    fileprivate let admission: TestRoomCoreAdmission

    func release(after proof: RoomHostDrainProof) async throws {
        try await admission.release(routing, after: proof)
    }
}

func withTestRoomCoreAdmission<T: Sendable>(host: ActorHostIdentity, shardID: String,
    _ body: (TestRoomCoreAdmission) async throws -> T) async rethrows -> T {
    try await body(TestRoomCoreAdmission(hostID: host.hostID, shardID: shardID))
}
