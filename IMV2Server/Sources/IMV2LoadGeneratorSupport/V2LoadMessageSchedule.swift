public struct V2LoadMessageSchedule: Sendable {
    private let messagesPerSecond: Double
    private let ticksPerSecond: Double
    private let shardIndex: Int
    private let shardCount: Int

    public init(messagesPerSecond: Double, ticksPerSecond: Int, shardIndex: Int = 0, shardCount: Int = 1) {
        precondition(messagesPerSecond.isFinite && messagesPerSecond >= 0 && ticksPerSecond > 0)
        precondition(shardCount > 0 && shardIndex >= 0 && shardIndex < shardCount)
        self.messagesPerSecond = messagesPerSecond
        self.ticksPerSecond = Double(ticksPerSecond)
        self.shardIndex = shardIndex
        self.shardCount = shardCount
    }

    public func count(atTick tick: Int) -> Int {
        cumulativeShardCount(afterTicks: tick + 1) - cumulativeShardCount(afterTicks: tick)
    }

    private func cumulativeShardCount(afterTicks ticks: Int) -> Int {
        let scheduled = Double(ticks) / ticksPerSecond * messagesPerSecond
        // Round each phase boundary independently, allowing one floating-point step at integers.
        let globalCount = Int(scheduled.nextUp.rounded(.down))
        // Assign consecutive global message positions to shards in round-robin order.
        let (perShard, remainder) = globalCount.quotientAndRemainder(dividingBy: shardCount)
        return perShard + (shardIndex < remainder ? 1 : 0)
    }
}
