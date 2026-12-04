import IMV2ActorContracts
@testable import IMV2ActorApplication

/// The integration fixture supplies process epochs. Routing is the production fixed-Core implementation.
/// Exclusive PostgreSQL admission and crash recovery are exercised in GatewaySingleRoomCoreAuthorityTests.
actor TestRoomCoreAdmission {
    enum Failure: Error { case alreadyRunning, wrongIdentity }

    private let hostID: V2ActorHostID
    private let shardID: String
    private(set) var currentHost: V2ActorHostIdentity?
    private var epoch: UInt64 = 0

    init(hostID: V2ActorHostID, shardID: String) {
        self.hostID = hostID
        self.shardID = shardID
    }

    func acquire(_ identity: V2ActorHostIdentity, shard: String) throws -> TestRoomCoreLease {
        guard shard == shardID, identity.hostID == hostID else { throw Failure.wrongIdentity }
        guard currentHost == nil else { throw Failure.alreadyRunning }
        let authority = try V2RoomActorPlacementGrant(host: identity, epoch: epoch + 1)
        let routing = V2SingleRoomCorePlacement(authority: authority, allowedShards: [shardID], qualification: .standalone())
        currentHost = identity
        epoch = authority.epoch
        return .init(routing: routing, admission: self)
    }

    fileprivate func release(_ routing: V2SingleRoomCorePlacement, after proof: V2RoomHostDrainProof) throws {
        guard proof.host == routing.authority.host else { throw Failure.wrongIdentity }
        if currentHost == proof.host, epoch == routing.authority.epoch {
            routing.qualification.revoke()
            currentHost = nil
        }
    }
}

struct TestRoomCoreLease: Sendable {
    let routing: V2SingleRoomCorePlacement
    fileprivate let admission: TestRoomCoreAdmission

    func release(after proof: V2RoomHostDrainProof) async throws {
        try await admission.release(routing, after: proof)
    }
}

func withTestRoomCoreAdmission<T: Sendable>(host: V2ActorHostIdentity, shardID: String,
    _ body: (TestRoomCoreAdmission) async throws -> T) async rethrows -> T {
    try await body(TestRoomCoreAdmission(hostID: host.hostID, shardID: shardID))
}
