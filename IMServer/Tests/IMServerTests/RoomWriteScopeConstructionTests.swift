@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

struct RoomWriteScopeConstructionTests {
    @Test("Forward pair construction requires both routes and matching activations")
    func forwardSourceSelection() throws {
        let source = UUID(), target = UUID()
        let route = try RoomShardRoute(shardID: "room-a", epoch: 1)
        let host = ActorHostIdentity(hostID: try .init("room-writer"), incarnationID: UUID())
        let tokens = try [source, target].map {
            RoomActivationToken(roomID: .init(uuid: $0),
                owner: try .init(shardID: "room-a", epoch: 1),
                activationEpoch: try .init(1), host: host)
        }
        let activation = try RoomActivationWriteScope(tokens: tokens)
        let pair = try RoomWriteOwnerSelection.actorForwardPair(
            activation: activation, routes: [source: route, target: route],
            source: source, target: target)
        #expect(pair.forwardSource == source)
        #expect(pair.routes?[source] == route)
        #expect(pair.routes?[target] == route)
        #expect(throws: RoomOwnerFenceError.ownerChanged) {
            try RoomWriteOwnerSelection.actorForwardPair(
                activation: activation, routes: [target: route], source: source, target: target)
        }
        #expect(throws: RoomOwnerFenceError.ownerChanged) {
            try RoomWriteOwnerSelection.actorForwardPair(
                activation: activation,
                routes: [source: try .init(shardID: "room-a", epoch: 2), target: route],
                source: source, target: target)
        }
    }

    @Test("Activation can be selected without an owner route")
    func activationWithoutRoute() throws {
        let room = UUID()
        let token = RoomActivationToken(
            roomID: .init(uuid: room),
            owner: try .init(shardID: "room-a", epoch: 1),
            activationEpoch: try .init(1),
            host: .init(hostID: try .init("room-writer"), incarnationID: UUID()))
        let activation = try RoomActivationWriteScope(tokens: [token])
        let selected = RoomWriteOwnerSelection().withActivation(activation)
        #expect(selected.routes == nil)
        #expect(try selected.activation?.token(for: room) == token)
    }

    @Test("Forward scope preserves a same-room operation and verifies route epochs")
    func forwardActivationSelection() throws {
        let room = UUID()
        let token = RoomActivationToken(
            roomID: .init(uuid: room),
            owner: try .init(shardID: "room-a", epoch: 1),
            activationEpoch: try .init(1),
            host: .init(hostID: try .init("room-writer"), incarnationID: UUID()))
        let activation = try RoomActivationWriteScope(tokens: [token])
        let route = try RoomShardRoute(shardID: "room-a", epoch: 1)
        let selected = try RoomWriteOwnerSelection.actorForwardPair(
            activation: activation, routes: [room: route], source: room, target: room)
        #expect(selected.forwardSource == room)
        #expect(try selected.activation?.token(for: room) == token)
        #expect(throws: RoomOwnerFenceError.ownerChanged) {
            try RoomWriteOwnerSelection.actorForwardPair(
                activation: activation,
                routes: [room: try .init(shardID: "room-a", epoch: 2)],
                source: room, target: room)
        }
    }

}
