import Foundation
import Testing
import IMActorSystem
@testable import IMV2ActorCluster

@Suite struct V2RoomSendWindowTests {
    @Test func stalledPhysicalReplyStopsOnlyItsOwnGatewayGrants() throws {
        let pool = V2CoreSendCapacity(maximum: .init(requests: 8, bytes: 80))
        let a = pool.open(try V2ActorServiceID("a"), session: UUID(), maximumGap: 8)
        let b = pool.open(try V2ActorServiceID("b"), session: UUID(), maximumGap: 8)
        let path = IMReplyChannelState()
        let one = V2RoomSendCost(requests: 1, bytes: 10), two = V2RoomSendCost(requests: 2, bytes: 20)
        _ = try pool.update(a, demand: one, returned: .zero)
        try a.accept(.init(batch: 1, cost: one), measured: [10], replyPath: path)
        a.finish(1, item: 0)
        path.setWritable(false)
        #expect(try pool.update(a, demand: two, returned: .zero) == one)
        #expect(try pool.update(b, demand: two, returned: .zero) == two)
        path.setWritable(true)
        #expect(try pool.update(a, demand: two, returned: .zero) == two)
    }

    @Test func refillWhileADataBatchIsStillOnTheNetwork() throws {
        let pool = V2CoreSendCapacity(maximum: .init(requests: 8, bytes: 80))
        let id = UUID()
        let account = pool.open(try V2ActorServiceID("edge"), session: id, maximumGap: 8)
        let first = V2RoomSendCost(requests: 2, bytes: 20), next = V2RoomSendCost(requests: 4, bytes: 40)
        _ = try pool.update(account, demand: first, returned: .zero)
        // No data or business result has reached Core yet.
        #expect(try pool.update(account, demand: next, returned: .zero) == next)
        #expect(try pool.update(account, demand: next, returned: .zero) == next)
        #expect(pool.snapshot()["free_bytes"] == 40)
    }

    @Test func twoGatewaysShareOneBudgetWhileOldWorkSettles() throws {
        let full = V2RoomSendCost(requests: 2, bytes: 100)
        let one = V2RoomSendCost(requests: 1, bytes: 50)
        let pool = V2CoreSendCapacity(maximum: full)
        let a = try V2ActorServiceID("gateway-a"), b = try V2ActorServiceID("gateway-b")
        let old = pool.open(a, session: UUID(), maximumGap: 8)
        #expect(try pool.update(old, demand: full, returned: .zero) == full)
        let other = pool.open(b, session: UUID(), maximumGap: 8)
        #expect(try pool.update(other, demand: full, returned: .zero) == .zero)
        try old.accept(.init(batch: 1, cost: full), measured: [50, 50])
        let replacement = pool.open(a, session: UUID(), maximumGap: 8)
        #expect(pool.snapshot()["fenced_requests"] == 2)
        old.finish(1, item: 0)
        old.finish(1, item: 0)
        #expect(try pool.update(other, demand: full, returned: .zero) == one)
        #expect(try pool.update(replacement, demand: full, returned: .zero) == .zero)
        #expect(throws: V2RoomSendWindowError.staleSession) {
            try old.accept(.init(batch: 2, cost: one), measured: [50])
        }
        old.finish(1, item: 1)
        pool.retire(other)
        pool.retire(replacement)
        #expect(pool.snapshot()["free_bytes"] == 100)
        #expect(pool.snapshot()["free_requests"] == 2)
    }

    @Test func partialCompletionAndFencingConserveBothDimensions() throws {
        let id = UUID()
        var gateway = V2GatewayCoreSendWindow(sessionID: id)
        var core = V2RoomCoreSessionWindow(sessionID: id, maximumGap: 2)
        let total = V2RoomSendCost(requests: 5, bytes: 100)
        let grant = try core.grant(total)
        try gateway.observeGrant(sessionID: id, cumulative: grant)
        try gateway.observeGrant(sessionID: id, cumulative: grant)
        let cost = V2RoomSendCost(requests: 2, bytes: 50)
        let batch = try gateway.spend(cost)
        try core.accept(sessionID: id, batch: batch, measuredBytes: [10, 40], claimed: cost)
        let early = core.finish(batch: batch, item: 1)
        #expect(early == .init(requests: 1, bytes: 40))
        #expect(core.finish(batch: batch, item: 1) == .zero)
        #expect(try gateway.available == .init(requests: 3, bytes: 50))
        let giveBack = try gateway.returnIdle(.init(requests: 1, bytes: 30))
        let idle = try core.returnIdle(sessionID: id, cumulative: giveBack)
        #expect(try core.returnIdle(sessionID: id, cumulative: giveBack) == .zero)
        let unclaimed = core.fence()
        #expect(core.fence() == .zero)
        #expect(!core.drained)
        #expect(throws: V2RoomSendWindowError.staleSession) {
            try core.accept(sessionID: id, batch: 2, measuredBytes: [5], claimed: .init(requests: 1, bytes: 5))
        }
        let late = core.finish(batch: batch, item: 0)
        #expect(core.drained)
        #expect(try early.adding(idle).adding(unclaimed).adding(late) == total)
    }

    @Test func reorderedBatchesAndFailedClaimsDoNotReopenSequenceNumbers() throws {
        let id = UUID()
        var core = V2RoomCoreSessionWindow(sessionID: id, maximumGap: 2)
        let initial = V2RoomSendCost(requests: 2, bytes: 10)
        _ = try core.grant(initial)
        let cost = V2RoomSendCost(requests: 1, bytes: 5)
        #expect(throws: V2RoomSendWindowError.sequenceOutsideWindow) {
            try core.accept(sessionID: id, batch: 3, measuredBytes: [5], claimed: cost)
        }
        #expect(throws: V2RoomSendWindowError.invalidCost) {
            try core.accept(sessionID: id, batch: 2, measuredBytes: [6], claimed: cost)
        }
        #expect(core.unclaimed == initial)
        for batch: UInt64 in [2, 1] {
            try core.accept(sessionID: id, batch: batch, measuredBytes: [5], claimed: cost)
            #expect(core.finish(batch: batch, item: 0) == cost)
            #expect(throws: V2RoomSendWindowError.repeatedBatch) {
                try core.accept(sessionID: id, batch: batch, measuredBytes: [5], claimed: cost)
            }
        }
        #expect(core.unclaimed == .zero)
    }
}
