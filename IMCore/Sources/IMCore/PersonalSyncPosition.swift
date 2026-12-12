/// Local durable state, never authority to advance the server acknowledgement.
public struct PersonalSyncPosition: Sendable, Equatable {
    public let generation: UInt64
    public let appliedSequence: UInt64

    public static let initial = Self(generation: 1, appliedSequence: 0)

    public init(generation: UInt64, appliedSequence: UInt64) {
        self.generation = generation
        self.appliedSequence = appliedSequence
    }
}
