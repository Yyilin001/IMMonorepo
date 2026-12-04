@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
import Foundation
import IMV2ActorContracts
@testable import IMV2ActorRuntime
import IMV2Core
@testable import IMV2Server
@testable import IMV2ServerInfrastructure
import Testing

@Suite("Room actor pressure observations")
struct V2RoomActorMetricsTests {
    @Test("caller-only metrics do not invent a zero-valued host")
    func callerOnly() {
        let value = V2RoomRuntimeMetricsSnapshot(host: nil, commands: nil)
        let text = v2RoomActorMetricLines(value).joined(separator: "\n")
        #expect(!text.contains("cached_locations"))
        #expect(!text.contains("resolution_waiters"))
        #expect(!text.contains("active_rooms"))
        #expect(!text.contains("outstanding_commands"))
    }

    @Test("membership observations distinguish callers, pending state and qualified gateways")
    func membershipObservations() {
        func render(_ membership: V2RoomMembershipMetricsSnapshot?) -> String {
            v2RoomActorMetricLines(.init(host: nil, commands: nil,
                membership: membership)).joined(separator: "\n")
        }
        #expect(!render(nil).contains("im_v2_room_membership_"))
        let pending = render(.init(revision: nil, confirmed: false, configuredHosts: 2, healthyHosts: 0))
        #expect(pending.contains("im_v2_room_membership_confirmed 0"))
        #expect(!pending.contains("im_v2_room_membership_revision"))
        #expect(!pending.contains("im_v2_room_membership_realtime_"))
        let qualified = render(.init(revision: 7, confirmed: true, configuredHosts: 2, healthyHosts: 2,
            realtimeRevision: 7, realtimeQualified: true))
        for sample in ["revision 7", "confirmed 1", "configured_hosts 2", "healthy_hosts 2", "realtime_revision 7", "realtime_qualified 1"] {
            #expect(qualified.contains("im_v2_room_membership_" + sample))
        }
        #expect(!qualified.contains("hostID="))
    }

    @Test("scraping after release preserves the process peak without retaining room identity")
    func releasedPermits() async throws {
        let budget = V2RoomCommandBudget(configuration: try .init())
        let permit = try await budget.acquire(roomID: RoomID("private-room"),
            byteCount: 32)
        #expect(await budget.release(permit))
        let state = await budget.snapshot()
        let value = V2RoomRuntimeMetricsSnapshot(host: .init(accepting: true,
            activeRooms: 2, pendingRooms: 3, activationWaiters: 4, restoringRooms: 1, retiringRooms: 1, executingRooms: 1, idleSubscriptionRooms: 1),
            commands: state)
        let text = v2RoomActorMetricLines(value).joined(separator: "\n")
        #expect(text.contains("im_v2_room_actor_outstanding_commands 0"))
        #expect(text.contains("im_v2_room_actor_peak_outstanding_commands 1"))
        #expect(text.contains("im_v2_room_actor_peak_outstanding_bytes 32"))
        #expect(text.contains("im_v2_room_actor_active_rooms 2"))
        #expect(text.contains("im_v2_room_actor_executing_rooms 1"))
        #expect(text.contains("im_v2_room_actor_idle_subscription_rooms 1"))
        #expect(!text.contains("private-room"))
        let allowedStages = Set(V2RoomTransportRecoveryStage.allCases.map(\.rawValue))
        for line in text.split(separator: "\n") where line.contains("{") {
            #expect(line.hasPrefix("im_v2_room_transport_recovery_"))
            let labels = line.split(separator: "{")[1].split(separator: "}")[0]
            #expect(allowedStages.contains { labels == "stage=\"\($0)\"" })
        }
        #expect(await budget.snapshot() == state)
    }
}
