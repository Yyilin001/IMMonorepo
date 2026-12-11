/// Bounds retained room work. Execution concurrency comes from the physical pool.
public struct SendOperationSchedulingConfiguration: Equatable, Sendable {
    public let maximumPendingRequests: Int
    public let pipelineDepth: Int

    public let maximumCrossRoomMessages: Int
    public let crossRoomLingerMilliseconds: Int
    public static let supportedCrossRoomMessageLimit = 1...64
    public static let supportedCrossRoomLingerMilliseconds = 0...25
    public static let maximumCrossRoomBytes = 128 * 1024

    public init(
        maximumPendingRequests: Int = 1_024,
        pipelineDepth: Int = 1,
        maximumCrossRoomMessages: Int = 1,
        crossRoomLingerMilliseconds: Int = 0
    ) {
        precondition(Self.supportedCrossRoomMessageLimit.contains(maximumCrossRoomMessages))
        precondition(Self.supportedCrossRoomLingerMilliseconds.contains(crossRoomLingerMilliseconds))
        self.maximumCrossRoomMessages = maximumCrossRoomMessages
        self.crossRoomLingerMilliseconds = crossRoomLingerMilliseconds
        precondition(maximumPendingRequests > 0)
        precondition((1...2).contains(pipelineDepth))
        self.maximumPendingRequests = maximumPendingRequests
        self.pipelineDepth = pipelineDepth
    }
}
