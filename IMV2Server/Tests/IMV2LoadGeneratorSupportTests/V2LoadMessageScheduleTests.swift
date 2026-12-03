import IMV2LoadGeneratorSupport
import Testing

struct V2LoadMessageScheduleTests {
    @Test func twelveShardsOfferExactlyTenThousandMessagesEachSecond() {
        let shards = (0..<12).map {
            V2LoadMessageSchedule(messagesPerSecond: 10_000, ticksPerSecond: 10, shardIndex: $0, shardCount: 12)
        }
        for tick in 0..<900 {
            #expect(shards.reduce(0) { $0 + $1.count(atTick: tick) } == 1_000)
        }
        for shard in shards {
            #expect((0..<900).reduce(0) { $0 + shard.count(atTick: $1) } == 75_000)
        }
    }

    @Test func unevenAndFractionalTrafficKeepsExactTotalsAcrossShards() {
        let shards = (0..<7).map {
            V2LoadMessageSchedule(messagesPerSecond: 3.5, ticksPerSecond: 100, shardIndex: $0, shardCount: 7)
        }
        let totals = shards.map { shard in (0..<500).reduce(0) { $0 + shard.count(atTick: $1) } }
        #expect(totals == [3, 3, 3, 2, 2, 2, 2])
        let idle = V2LoadMessageSchedule(messagesPerSecond: 0, ticksPerSecond: 10)
        #expect(idle.count(atTick: 0) == 0)
    }

    @Test func explicitlyScaledStandaloneRateDoesNotAccumulateRoundingError() {
        let schedule = V2LoadMessageSchedule(messagesPerSecond: 10_000 * (1.0 / 12), ticksPerSecond: 10)
        #expect((0..<900).reduce(0) { $0 + schedule.count(atTick: $1) } == 75_000)
    }
}
