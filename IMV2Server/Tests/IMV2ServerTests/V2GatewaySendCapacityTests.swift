import NIOPosix
import Foundation
import Testing
@testable import IMV2ServerGateway

@Suite struct V2GatewaySendCapacityTests {
    @Test func busyWorkerCanBorrowAndRetireWithoutLeakingLargeFrames() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        do {
            let pool = V2GatewaySendCapacity(maximumBytes: 128, maximumRequests: 8, workers: 2)
            let loops = Array(group.makeIterator())
            let accounts = loops.map { V2GatewaySendAccount(lane: pool.lane(on: $0), maximumExecuting: 8, maximumBytes: 128) }
            func acquire(_ worker: Int, _ bytes: Int) async throws -> V2GatewaySendTicket {
                let end = ContinuousClock.now + .seconds(2)
                while ContinuousClock.now < end {
                    if case .admitted(let ticket) = try await loops[worker].submit({ accounts[worker].admit(bytes: bytes) }).get() {
                        return ticket
                    }
                    try await Task.sleep(for: .milliseconds(2))
                }
                throw CancellationError()
            }
            // A 112-byte frame also needs unused base capacity from the idle worker.
            let large = try await acquire(0, 112)
            let small = try await acquire(1, 16)
            #expect(pool.metricsSnapshot().reservedBytes == 128)
            if case .admitted = try await loops[0].submit({ accounts[0].admit(bytes: 1) }).get() {
                Issue.record("Exceeded process byte capacity")
            }
            await small.finish()
            await large.finish()
            try await pool.retireWorkers(on: group, deadline: .now + .seconds(2))
            #expect(pool.metricsSnapshot().reservedBytes == 0)
            #expect(pool.metricsSnapshot().inFlightRequests == 0)
        } catch {
            try await group.shutdownGracefully()
            throw error
        }
        try await group.shutdownGracefully()
    }
}
