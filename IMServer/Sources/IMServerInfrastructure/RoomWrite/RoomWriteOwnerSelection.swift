import Foundation
import IMServerContracts

/// Immutable owner and activation selection for one write-store value copy.
/// SQL still verifies these selected facts after taking the operation lock.
struct RoomWriteOwnerSelection: Sendable {
    private(set) var routes: [UUID: RoomShardRoute]?
    private(set) var activation: RoomActivationWriteScope?
    private(set) var forwardSource: UUID?

    init() {
        routes = nil
        activation = nil
        forwardSource = nil
    }

    private init(routes: [UUID: RoomShardRoute]?,
                 activation: RoomActivationWriteScope?, forwardSource: UUID?) {
        self.routes = routes
        self.activation = activation
        self.forwardSource = forwardSource
    }

    func withActivation(_ activation: RoomActivationWriteScope) -> Self {
        var copy = self
        copy.activation = activation
        return copy
    }

    static func actorForwardPair(
        activation: RoomActivationWriteScope,
        routes: [UUID: RoomShardRoute],
        source: UUID,
        target: UUID
    ) throws -> Self {
        guard Set(routes.keys) == Set([source, target]),
              let sourceRoute = routes[source], let targetRoute = routes[target] else {
            throw RoomOwnerFenceError.ownerChanged
        }
        for (room, route) in [(source, sourceRoute), (target, targetRoute)] {
            let token = try activation.token(for: room)
            guard route.shardID == token.owner.shardID, route.epoch == token.owner.epoch else {
                throw RoomOwnerFenceError.ownerChanged
            }
        }
        return .init(routes: routes, activation: activation, forwardSource: source)
    }
}
