import NIOPosix
import Foundation
import Testing
@testable import IMServerGateway

@Suite struct GatewaySendCapacityTests {
    @Test func connectionAdmitsOneHundredAndReusesReleasedCapacity() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let loop = group.next()
            let pool = GatewaySendCapacity(maximumBytes: 1024, maximumRequests: 512, workers: 1)
            let account = GatewaySendAccount(lane: pool.lane(on: loop), maximumExecuting: 100, maximumBytes: 512)
            let tickets = try await loop.submit {
                (0..<100).compactMap { _ -> GatewaySendTicket? in
                    guard case .admitted(let ticket) = account.admit(bytes: 1) else { return nil }
                    return ticket
                }
            }.get()
            try #require(tickets.count == 100)
            if case .admitted(let extra) = try await loop.submit({ account.admit(bytes: 1) }).get() {
                Issue.record("The 101st simultaneous send must be rejected")
                await extra.finish()
            }
            await tickets[0].finish()
            if case .admitted(let next) = try await loop.submit({ account.admit(bytes: 1) }).get() {
                await next.finish()
            } else {
                Issue.record("A released slot must be reusable")
            }
            for ticket in tickets.dropFirst() { await ticket.finish() }
            try await pool.retireWorkers(on: group, deadline: .now + .seconds(2))
            #expect(pool.metricsSnapshot().inFlightRequests == 0)
            #expect(pool.metricsSnapshot().reservedBytes == 0)
        } catch {
            try await group.shutdownGracefully()
            throw error
        }
        try await group.shutdownGracefully()
    }

    @Test func busyWorkerCanBorrowAndRetireWithoutLeakingLargeFrames() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        do {
            let pool = GatewaySendCapacity(maximumBytes: 128, maximumRequests: 8, workers: 2)
            let loops = Array(group.makeIterator())
            let accounts = loops.map { GatewaySendAccount(lane: pool.lane(on: $0), maximumExecuting: 8, maximumBytes: 128) }
            func acquire(_ worker: Int, _ bytes: Int) async throws -> GatewaySendTicket {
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
