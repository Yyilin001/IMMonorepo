import Foundation
import NIOCore
import NIOPosix
import Synchronization
import IMCore
@testable import IMServerGateway

/// 测试中的逻辑连接也绑定正式 Socket Gate，许可检查在所属 EventLoop 上执行。
private enum SubscriptionSocketFixtures {
    static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    struct Key: Hashable {
        let authority: ObjectIdentifier
        let connection: UUID
        let lifecycle: UUID
        let user: UserID
    }
    static let gates = Mutex<[Key: RoomSubscriptionSocketGate]>([:])
}

extension GatewayRoomSubscriptionAuthority {
    func registerFixtureConnection(_ connectionID: UUID, userID: UserID, lifecycle: UUID,
                                   eventLoop: (any EventLoop)? = nil) async -> Bool {
        guard registerConnection(connectionID, userID: userID, lifecycle: lifecycle) else { return false }
        let key = SubscriptionSocketFixtures.Key(authority: ObjectIdentifier(self), connection: connectionID,
                                                  lifecycle: lifecycle, user: userID)
        let gate: RoomSubscriptionSocketGate
        if let existing = SubscriptionSocketFixtures.gates.withLock({ $0[key] }) { gate = existing }
        else {
            let loop = eventLoop ?? SubscriptionSocketFixtures.group.next()
            gate = try! await loop.submit { RoomSubscriptionSocketGate(eventLoop: loop) }.get()
            SubscriptionSocketFixtures.gates.withLock { $0[key] = gate }
        }
        await bindSocket(connectionID, lifecycle: lifecycle, gate: gate)
        return true
    }

    func enqueueFixtureIfCurrent(_ permit: Permit,
                                 enqueue: @escaping @Sendable () -> Void) async -> Bool {
        guard let gate = permit.socketGate else { return false }
        return (try? await gate.eventLoop.submit { self.enqueueIfCurrent(permit, enqueue: enqueue) }.get()) ?? false
    }
}

import IMActorContracts
private let networkDeliveryGateway = GatewayRealtimeIdentity(nodeID: "fixture", serviceID: "fixture", incarnationID: UUID())
extension GatewayRoomSubscriptionAuthority {
    func installTestSession(fence: RoomSubscriptionFence, serviceID: String,
                            afterAuthoritativeReset: Bool = false) async -> Bool {
        let session = RoomDeliverySession(host: fence.activation.host, gateway: networkDeliveryGateway, generation: 1)
        guard applyDeliverySession(.init(session: session, kind: .open, sequence: 1), serviceID: serviceID) == .accepted else { return false }
        return await install(fence: fence, serviceID: serviceID, session: session, afterAuthoritativeReset: afterAuthoritativeReset)
    }
}
extension GatewayRoomSubscriptionIngress {
    func installTestSession(fence: RoomSubscriptionFence, sourceShardID: String, serviceID: String,
                            afterAuthoritativeReset: Bool = false) async -> Bool {
        guard fence.activation.owner.shardID == sourceShardID else { return false }
        return await authority.installTestSession(fence: fence, serviceID: serviceID, afterAuthoritativeReset: afterAuthoritativeReset)
    }
}
func testNetworkDeliverySession(fence: RoomSubscriptionFence, gateway: GatewayRealtimeIdentity,
                                authority: GatewayRoomSubscriptionAuthority) -> RoomDeliverySession {
    let session = RoomDeliverySession(host: fence.activation.host, gateway: gateway, generation: 1)
    _ = authority.applyDeliverySession(.init(session: session, kind: .open, sequence: 1), serviceID: "publisher")
    return session
}
