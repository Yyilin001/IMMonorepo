public struct V2LoadCapacityWindow: Codable, Equatable, Sendable {
    public let phase: String
    public let startUnixMilliseconds: Int64
    public let endUnixMilliseconds: Int64

    public init(phase: String, startUnixMilliseconds: Int64, endUnixMilliseconds: Int64) {
        self.phase = phase
        self.startUnixMilliseconds = startUnixMilliseconds
        self.endUnixMilliseconds = endUnixMilliseconds
    }
}

public struct V2LoadCapacityWindowCounter: Sendable {
    public struct Report: Encodable, Sendable {
        public let window: V2LoadCapacityWindow
        public let scheduled: Int
        public let acknowledged: Int
    }

    private let window: V2LoadCapacityWindow
    private let uptime: Range<UInt64>
    private var scheduled = 0
    private var acknowledged = 0

    public init?(window: V2LoadCapacityWindow, anchorUnixMilliseconds: Int64, anchorUptimeNanoseconds: UInt64) {
        guard !window.phase.isEmpty, anchorUnixMilliseconds > 0,
              window.startUnixMilliseconds >= anchorUnixMilliseconds,
              window.endUnixMilliseconds > window.startUnixMilliseconds else { return nil }
        let startOffset = UInt64(window.startUnixMilliseconds - anchorUnixMilliseconds)
        let endOffset = UInt64(window.endUnixMilliseconds - anchorUnixMilliseconds)
        guard endOffset <= (UInt64.max - anchorUptimeNanoseconds) / 1_000_000 else { return nil }
        self.window = window
        uptime = (anchorUptimeNanoseconds + startOffset * 1_000_000)..<(anchorUptimeNanoseconds + endOffset * 1_000_000)
    }

    public mutating func recordScheduled(at uptimeNanoseconds: UInt64) {
        if uptime.contains(uptimeNanoseconds) { scheduled += 1 }
    }

    public mutating func recordAcknowledged(at uptimeNanoseconds: UInt64) {
        if uptime.contains(uptimeNanoseconds) { acknowledged += 1 }
    }

    public func report() -> Report {
        .init(window: window, scheduled: scheduled, acknowledged: acknowledged)
    }
}
