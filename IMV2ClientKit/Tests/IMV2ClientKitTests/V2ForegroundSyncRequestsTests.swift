import Foundation
import Testing
@testable import IMV2ClientRuntime

struct V2ForegroundSyncRequestsTests {
    private actor Attempts {
        private(set) var count = 0
        func firstFails(_ error: V2RealtimeTransportError) throws {
            count += 1
            if count == 1 { throw error }
        }
    }

    @Test func rateLimitWaitsAndOneRetryCoversAQueuedHint() async throws {
        let attempts = Attempts(), gate = V2SyncOperationGate()
        let (sleeping, start) = AsyncStream<ContinuousClock.Instant>.makeStream()
        let (release, wake) = AsyncStream<Void>.makeStream()
        let error = V2RealtimeTransportError.server(code: "RATE_LIMITED", retryable: true, retryAfterSeconds: 7, currentRevision: nil)
        let requests = V2ForegroundSyncRequests(gate: gate, sleepUntil: { deadline in
            start.yield(deadline)
            for await _ in release { break }
        }) { try await attempts.firstFails(error) }
        let before = ContinuousClock.now
        let initial = Task { try await requests.run() }
        var iterator = sleeping.makeAsyncIterator()
        let deadline = try #require(await iterator.next())
        #expect(deadline >= before.advanced(by: .seconds(7)))
        let hint = Task { try await requests.run() }
        while await gate.waitingOperationCount == 0 { await Task.yield() }
        #expect(await attempts.count == 1)
        wake.yield(())
        try await initial.value
        try await hint.value
        #expect(await attempts.count == 2)
        try await requests.run() // A later hint still needs another durable pull.
        #expect(await attempts.count == 3)
    }

    @Test func cancellationWhileThrottledDoesNotRunAnotherPull() async throws {
        let attempts = Attempts()
        let (sleeping, start) = AsyncStream<Void>.makeStream()
        let requests = V2ForegroundSyncRequests(sleepUntil: { deadline in
            start.yield(())
            try await ContinuousClock().sleep(until: deadline)
        }) {
            try await attempts.firstFails(.server(code: "RATE_LIMITED", retryable: true, retryAfterSeconds: 60, currentRevision: nil))
        }
        let task = Task { try await requests.run() }
        var i = sleeping.makeAsyncIterator()
        _ = await i.next()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await attempts.count == 1)
    }

    @Test func authorizationAndNonretryableResponsesStillFail() async throws {
        for error: V2RealtimeTransportError in [
            .server(code: "FORBIDDEN", retryable: false, retryAfterSeconds: 0, currentRevision: nil),
            .server(code: "RATE_LIMITED", retryable: false, retryAfterSeconds: 0, currentRevision: nil)
        ] {
            let attempts = Attempts()
            let requests = V2ForegroundSyncRequests { try await attempts.firstFails(error) }
            await #expect(throws: error) { try await requests.run() }
            #expect(await attempts.count == 1)
        }
    }
}
