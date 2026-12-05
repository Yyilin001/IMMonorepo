import Foundation
import Testing
import IMCore
import IMActorContracts
import IMServerContracts
@testable import IMServerApp

struct GatewayJournalRuntimeTests {
    @Test func coverageBurstsCoalesceWithoutLosingChangesDuringProofRead() {
        var work = GatewayJournalReconciliationWork()
        for _ in 0..<20 { work.request(partition: 7) }
        work.request(partition: 19)
        guard case .partitions(let first) = work.take() else { Issue.record("unexpected full scan"); return }
        #expect(first == [7, 19])
        // A renewal during the first pass's await must survive that pass.
        work.request(partition: 7)
        guard case .partitions(let next) = work.take() else { Issue.record("unexpected full scan"); return }
        #expect(next == [7])
        work.request(partition: 1)
        work.request(partition: nil) // periodic proof refresh includes all coverage
        work.request(partition: 2)
        guard case .all = work.take() else { Issue.record("lost full refresh"); return }
        work.request(partition: 3)
        guard case .partitions(let afterFull) = work.take() else { Issue.record("full refresh stuck"); return }
        #expect(afterFull == [3])
        guard case .partitions(let idle) = work.take() else { Issue.record("idle full refresh"); return }
        #expect(idle.isEmpty)
    }

    @Test func productionJournalRetainsOnlyUserControlsAndOrderedCut() {
        let room = RoomID(uuid: UUID()), user = UserID(uuid: UUID())
        let fence = RealtimeJournalProjectionFence(publisherIncarnationID: UUID(), sourceLeaseEpoch: 1,
            sourceLeaseToken: UUID(), sourceLeaseExpiresAt: .distantFuture, routingPartitionEpoch: 1,
            routingLeaseToken: UUID(), sessionID: UUID(), interestGeneration: 1, gatewayIncarnationID: UUID())
        let source = RealtimeJournalSource(sourceID: "source", incarnationID: UUID(), partitionID: 1)
        let userControl = RealtimeJournalProjectionEntry(sequence: 12,
            change: .userControlInvalidation(userID: user, controlVersion: 7, deviceID: nil, membershipRoomID: room))
        let input = RealtimeJournalProjectionBatch(source: source, fence: fence,
            payload: .changes(fromExclusive: 10, throughInclusive: 14, entries: [
                .init(sequence: 11, change: .head(roomID: room, highWatermark: 99, ownerEpoch: 0, permissionVersion: 1)),
                userControl,
                .init(sequence: 13, change: .controlInvalidation(roomID: room, ownerEpoch: 0, controlVersion: 2)),
                .init(sequence: 14, change: .invalidate(roomID: room))]))
        let filtered = GatewayJournalRuntime.userControlProjection(input)
        #expect(filtered.batchID == input.batchID && filtered.source == source && filtered.fence == fence)
        #expect(filtered.payload == .changes(fromExclusive: 10, throughInclusive: 14, entries: [userControl]))
        let grant = RealtimeJournalRoomAuthorization(roomID: room, ownerEpoch: 0, permissionVersion: 1,
            controlVersion: 2, viewerMembershipRevisions: [user: 0], highWatermark: 99)
        #expect(GatewayJournalRuntime.userControlProjection(.init(source: source, fence: fence,
            payload: .snapshot(cut: 14, rooms: [grant]))).payload == .snapshot(cut: 14, rooms: []))
        #expect(GatewayJournalRuntime.userControlProjection(.init(source: source, fence: fence,
            payload: .heads([.init(roomID: room, highWatermark: 99, ownerEpoch: 0, controlVersion: 2)]))).payload == .heads([]))
    }

    @Test func routingLeaseCannotRenewSourceBinding() {
        let host = GatewayRealtimeIdentity(nodeID: "gateway", serviceID: "gateway-service", incarnationID: UUID())
        let sourceToken = UUID(), routingToken = UUID()
        let fence = RealtimeJournalProjectionFence(publisherIncarnationID: host.incarnationID,
            sourceLeaseEpoch: 9, sourceLeaseToken: sourceToken, sourceLeaseExpiresAt: .distantFuture,
            routingPartitionEpoch: 4, routingLeaseToken: routingToken, sessionID: UUID(),
            interestGeneration: 2, gatewayIncarnationID: UUID())
        let routing = RealtimePartitionLease(partitionID: 3, identity: host, epoch: 4,
            token: routingToken, remainingLeaseSeconds: 30)
        #expect(!GatewayJournalRuntime.matchesSourceLease(routing, fence: fence, host: host))
        let source = RealtimePartitionLease(partitionID: 3, identity: host, epoch: 9,
            token: sourceToken, remainingLeaseSeconds: 30)
        #expect(GatewayJournalRuntime.matchesSourceLease(source, fence: fence, host: host))
        let replacement = RealtimePartitionLease(partitionID: 3, identity: host, epoch: 10,
            token: UUID(), remainingLeaseSeconds: 30)
        #expect(!GatewayJournalRuntime.matchesSourceLease(replacement, fence: fence, host: host))
    }
    @Test func wireWallClockCannotEstablishSourceAuthority() {
        let host = GatewayRealtimeIdentity(nodeID: "gateway", serviceID: "gateway-service", incarnationID: UUID())
        let token = UUID()
        let lease = RealtimePartitionLease(partitionID: 2, identity: host, epoch: 1,
            token: token, remainingLeaseSeconds: 3)
        let fence = RealtimeJournalProjectionFence(publisherIncarnationID: host.incarnationID,
            sourceLeaseEpoch: 1, sourceLeaseToken: token, sourceLeaseExpiresAt: .distantPast,
            routingPartitionEpoch: 99, routingLeaseToken: UUID(), sessionID: UUID(),
            interestGeneration: 2, gatewayIncarnationID: UUID())
        #expect(GatewayJournalRuntime.matchesSourceLease(lease, fence: fence, host: host))
        let other = GatewayRealtimeIdentity(nodeID: host.nodeID, serviceID: host.serviceID, incarnationID: UUID())
        #expect(!GatewayJournalRuntime.matchesSourceLease(lease, fence: fence, host: other))
    }
}
