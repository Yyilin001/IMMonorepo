import IMV2LoadGeneratorSupport
import Testing

struct V2LoadCapacityWindowTests {
    @Test func countsScheduledAndConfirmedTimesInTheSameHalfOpenWindow() throws {
        let window = V2LoadCapacityWindow(phase: "measured", startUnixMilliseconds: 5_500, endUnixMilliseconds: 95_500)
        var first = try #require(V2LoadCapacityWindowCounter(window: window,
            anchorUnixMilliseconds: 500, anchorUptimeNanoseconds: 42))
        var second = try #require(V2LoadCapacityWindowCounter(window: window,
            anchorUnixMilliseconds: 1_500, anchorUptimeNanoseconds: 100_042))
        first.recordScheduled(at: 5_000_000_041)
        first.recordScheduled(at: 5_000_000_042)
        first.recordAcknowledged(at: 95_000_000_041)
        first.recordAcknowledged(at: 95_000_000_042)
        second.recordScheduled(at: 4_000_100_042)
        second.recordAcknowledged(at: 94_000_100_042)
        #expect(first.report().window == second.report().window)
        #expect(first.report().scheduled == 1 && second.report().scheduled == 1)
        #expect(first.report().acknowledged == 1 && second.report().acknowledged == 0)
    }

    @Test func rejectsExpiredOrUnrepresentableWindow() {
        let window = V2LoadCapacityWindow(phase: "measured", startUnixMilliseconds: 2_000, endUnixMilliseconds: 3_000)
        #expect(V2LoadCapacityWindowCounter(window: window,
            anchorUnixMilliseconds: 2_001, anchorUptimeNanoseconds: 42) == nil)
        #expect(V2LoadCapacityWindowCounter(window: window,
            anchorUnixMilliseconds: 1_000, anchorUptimeNanoseconds: UInt64.max - 42) == nil)
    }
}
