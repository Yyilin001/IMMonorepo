import IMCore
import Crypto
import IMActorCluster
import IMActorContracts
import IMServerApplication
import IMServerContracts
import Foundation
import IMServer
import IMServerInfrastructure
import Testing
@testable import IMActorApplication

@Suite("Room actor deployment configuration rejects absent or invalid trust boundaries")
struct RoomActorApplicationConfigurationTests {
    @Test("application assembly reloads a validated discovery file and excludes the local Host")
    func discoveryFileReload() async throws {
        func peer(port: Int) throws -> RoomDiscoveryPeer {
            try .init(hostID: .init(uuid: UUID()), serviceID: .init("core"), address: "localhost",
                port: port, accessibleShardIDs: ["rooms"], maximumRooms: 256)
        }
        let local = try peer(port: 9001), remote = try peer(port: 9002), replacement = try peer(port: 9003)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(RoomActorApplicationConfiguration.discoveryPeerProvider(path: "  ", excluding: nil) == nil)
        let provider = try #require(RoomActorApplicationConfiguration.discoveryPeerProvider(
            path: url.path, excluding: local.hostID))
        try ServerJSON.encode([local, remote]).write(to: url)
        #expect(try await provider() == [remote])
        try ServerJSON.encode([replacement]).write(to: url)
        #expect(try await provider() == [replacement])
        try ServerJSON.encode([remote, remote]).write(to: url)
        await #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) { try await provider() }
        try Data(repeating: 0, count: 1_048_577).write(to: url)
        await #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) { try await provider() }
    }

    @Test func configurationIsRequired() throws {
        #expect(throws: RoomActorApplicationConfigurationError.missingConfiguration) {
            try RoomActorApplicationConfiguration(environment: EmptyEnvironment(),
                hostsRooms: true, configuredShardIDs: ["rooms"])
        }
    }

    @Test func retiredPlacementConfigurationFailsBeforeOpeningSecrets() throws {
        let document = RoomActorApplicationConfiguration.Document(placementControl: .init(), name: "gateway", address: "localhost",
            port: 7337, threadPoolSize: 1, serviceID: "gateway", hostID: nil,
            signingKeyPath: "/does-not-exist", certificatePath: "/does-not-exist",
            privateKeyPath: "/does-not-exist", trustRootPath: "/does-not-exist", trustAdmissionAuthorityServiceID: nil, services: [], peers: [], realtimePeers: [])
        #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) {
            try RoomActorApplicationConfiguration(document: document, hostsRooms: true,
                configuredShardIDs: ["rooms"])
        }
    }

    @Test("generated local deployment loads both host and caller identities",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_ACTOR_TEST_DEPLOYMENT_DIRECTORY"] != nil))
    func generatedDeployment() throws {
        let root = try #require(ProcessInfo.processInfo.environment["IM_ROOM_ACTOR_TEST_DEPLOYMENT_DIRECTORY"])
        for (name, isHost) in [("gateway", true), ("account", false)] {
            let configuration = try RoomActorApplicationConfiguration(
                environment: FileEnvironment(path: root + "/" + name + "/configuration.json"),
                hostsRooms: isHost, configuredShardIDs: ["rooms-primary"], batchWaitMilliseconds: 25)
            #expect((configuration.hostIdentity != nil) == isHost)
            #expect(configuration.signer.serviceID.rawValue == name)
            #expect(configuration.discovery.peers.count == 1)
            #expect(configuration.realtimePeers.count == (isHost ? 1 : 2))
            #expect(configuration.realtimePeers.contains { $0.nodeID == name && $0.serviceID == name })
            #expect(configuration.runtime.batchWait.rawValue == 25)
            let derived = try RoomActorApplicationConfiguration(
                environment: FileEnvironment(path: root + "/" + name + "/configuration.json"),
                hostsRooms: nil, configuredShardIDs: ["rooms-primary"])
            #expect((derived.hostIdentity != nil) == isHost)
            #expect(derived.serviceShardAccess.isEmpty == !isHost)
            #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) {
                try RoomActorApplicationConfiguration(
                    environment: FileEnvironment(path: root + "/" + name + "/configuration.json"),
                    hostsRooms: !isHost, configuredShardIDs: ["rooms-primary"])
            }
            for invalidDelay: Int64 in [0, 26] {
                #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) {
                    try RoomActorApplicationConfiguration(
                        environment: FileEnvironment(path: root + "/" + name + "/configuration.json"),
                        hostsRooms: isHost, configuredShardIDs: ["rooms-primary"],
                        batchWaitMilliseconds: invalidDelay)
                }
            }
        }
    }

    @Test("policy placement binds configured peers, endpoints and explicit roles",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_ACTOR_TEST_DEPLOYMENT_DIRECTORY"] != nil))
    func policyPlacementTrustBindings() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["IM_ROOM_ACTOR_TEST_DEPLOYMENT_DIRECTORY"])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: root + "/gateway/configuration.json"))
        var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let peers = try #require(object["peers"] as? [[String: Any]])
        let hostID = try #require(peers.first?["hostID"] as? String)
        var services = try #require(object["services"] as? [[String: Any]])
        for i in services.indices {
            services[i]["permissions"] = (services[i]["permissions"] as? [String] ?? []) + ["policyMutation", "policyRegistration"]
        }
        object["services"] = services
        object["policyPlacement"] = ["revision": 1, "partitionCount": 16,
            "owners": [["hostID": hostID, "endpoint": "rooms-primary", "partitions": Array(0..<16)]]]
        func load(_ value: [String: Any]) throws -> RoomActorApplicationConfiguration {
            let document = try JSONDecoder().decode(RoomActorApplicationConfiguration.Document.self,
                from: JSONSerialization.data(withJSONObject: value))
            return try .init(document: document, hostsRooms: true, configuredShardIDs: ["rooms-primary"])
        }
        let prepared = try load(object)
        #expect(prepared.policyPlacement?.partitionCount == 16)
        var larger = object
        var largerPeers = peers
        largerPeers[0]["maximumRooms"] = 20_834
        larger["peers"] = largerPeers
        let largerConfiguration = try load(larger)
        #expect(largerConfiguration.runtime.maximumActiveRooms == 20_834)
        #expect(largerConfiguration.discovery.peers.first?.maximumRooms == 20_834)
        do {
            _ = try await RoomActorApplication.start(configuration: prepared)
            Issue.record("Policy placement started without its authorization services")
        } catch RoomActorApplicationError.invalidRole {}
        var missingRole = object
        services[0]["permissions"] = ["userRoomCalls", "roomCoordination", "realtimePublish", "realtimeReceive"]
        missingRole["services"] = services
        #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) { try load(missingRole) }
        var wrongPeer = object
        wrongPeer["policyPlacement"] = ["revision": 1, "partitionCount": 1,
            "owners": [["hostID": UUID().uuidString, "endpoint": "rooms-primary", "partitions": [0]]]]
        #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) { try load(wrongPeer) }
        var wrongEndpoint = object
        wrongEndpoint["policyPlacement"] = ["revision": 1, "partitionCount": 1,
            "owners": [["hostID": hostID, "endpoint": "unconfigured", "partitions": [0]]]]
        #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) { try load(wrongEndpoint) }
    }

    @Test("Fixed deployment rejects Placement and overlapping Room Hosts while accepting disjoint N-Core peers",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_ACTOR_TEST_DEPLOYMENT_DIRECTORY"] != nil))
    func fixedCoreBoundaries() throws {
        let root = try #require(ProcessInfo.processInfo.environment["IM_ROOM_ACTOR_TEST_DEPLOYMENT_DIRECTORY"])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: root + "/gateway/configuration.json"))
        let original = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        func load(_ value: [String: Any], shards: Set<String> = ["rooms-primary"], hostsRooms: Bool = true) throws -> RoomActorApplicationConfiguration {
            let doc = try JSONDecoder().decode(RoomActorApplicationConfiguration.Document.self,
                from: JSONSerialization.data(withJSONObject: value))
            return try .init(document: doc, hostsRooms: hostsRooms, configuredShardIDs: shards)
        }
        #expect(try load(original).discovery.peers.count == 1)
        var withPlacement = original
        withPlacement["placementControl"] = ["voters": []]
        #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) { try load(withPlacement) }
        var withDuplicatePeers = original
        let peers = try #require(original["peers"] as? [[String: Any]])
        withDuplicatePeers["peers"] = peers + peers
        #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) { try load(withDuplicatePeers) }

        // Multi-Core disjoint shards and multi-owner policy placement succeed.
        let secondHostID = UUID()
        let secondKey = Curve25519.Signing.PrivateKey()
        var multiCore = original
        var services = try #require(original["services"] as? [[String: Any]])
        for idx in services.indices {
            services[idx]["shardIDs"] = ["rooms-primary", "rooms-secondary"]
        }
        services.append([
            "id": "core-b",
            "publicKeyBase64": secondKey.publicKey.rawRepresentation.base64EncodedString(),
            "permissions": ["userRoomCalls", "roomCoordination", "realtimePublish", "realtimeReceive", "policyMutation", "policyRegistration"],
            "hostIDs": [secondHostID.uuidString],
            "shardIDs": ["rooms-primary", "rooms-secondary"],
            "userBucketIDs": ["users-primary"],
            "gatewayNodeIDs": ["core-b"],
        ])
        multiCore["services"] = services
        var firstPeer = peers[0]
        let firstHostIDString = try #require(firstPeer["hostID"] as? String)
        firstPeer["shardIDs"] = ["rooms-primary"]
        let secondPeer: [String: Any] = [
            "hostID": secondHostID.uuidString,
            "serviceID": "core-b",
            "address": "core-b",
            "port": 7347,
            "shardIDs": ["rooms-secondary"],
            "maximumRooms": 8_000,
        ]
        multiCore["peers"] = [firstPeer, secondPeer]
        var realtimePeers = try #require(original["realtimePeers"] as? [[String: Any]])
        realtimePeers.append(["nodeID": "core-b", "serviceID": "core-b", "address": "core-b", "port": 7347])
        multiCore["realtimePeers"] = realtimePeers
        multiCore["policyPlacement"] = [
            "revision": 1,
            "partitionCount": 16,
            "owners": [
                ["hostID": firstHostIDString, "endpoint": "rooms-primary", "partitions": Array(0..<8)],
                ["hostID": secondHostID.uuidString, "endpoint": "rooms-secondary", "partitions": Array(8..<16)],
            ],
        ]
        let loadedMulti = try load(multiCore, shards: ["rooms-primary", "rooms-secondary"])
        #expect(loadedMulti.discovery.peers.count == 2)
        #expect(loadedMulti.allowedShards == ["rooms-primary"])
        #expect(loadedMulti.peerHostByShardID["rooms-primary"]?.uuidValue?.uuidString.lowercased() == firstHostIDString.lowercased())
        #expect(loadedMulti.peerHostByShardID["rooms-secondary"] == ActorHostID(uuid: secondHostID))
        #expect(loadedMulti.allowedRealtimeOwnerNodeIDs == ["gateway", "core-b"])
        #expect(loadedMulti.fixedRealtimeOwnerNodeID == nil)

        // Overlapping shard assignment across two peers must fail.
        var overlapping = multiCore
        var overlappingSecond = secondPeer
        overlappingSecond["shardIDs"] = ["rooms-primary", "rooms-secondary"]
        overlapping["peers"] = [firstPeer, overlappingSecond]
        #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) {
            try load(overlapping, shards: ["rooms-primary", "rooms-secondary"])
        }
    }

    @Test("Fixed deployment rejects runtime membership configuration",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_ACTOR_TEST_DEPLOYMENT_DIRECTORY"] != nil))
    func rejectsDynamicMembership() throws {
        let root = try #require(ProcessInfo.processInfo.environment["IM_ROOM_ACTOR_TEST_DEPLOYMENT_DIRECTORY"])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: root + "/gateway/configuration.json"))
        let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        for field in ["serviceMembershipShard", "trustAdmissionAuthorityServiceID", "trustAdmissionDirectory"] {
            var legacy = object
            legacy[field] = "deprecated"
            let document = try JSONDecoder().decode(RoomActorApplicationConfiguration.Document.self,
                from: JSONSerialization.data(withJSONObject: legacy))
            #expect(throws: RoomActorApplicationConfigurationError.invalidConfiguration) {
                try RoomActorApplicationConfiguration(document: document, hostsRooms: true,
                    configuredShardIDs: ["rooms-primary"])
            }
        }
    }

    private struct FileEnvironment: RuntimeEnvironment {
        let path: String
        func value(for key: String) -> String? {
            key == "IM_ROOM_ACTOR_CONFIGURATION_FILE" ? path : nil
        }
    }

    private struct EmptyEnvironment: RuntimeEnvironment {
        func value(for key: String) -> String? { nil }
    }
}
