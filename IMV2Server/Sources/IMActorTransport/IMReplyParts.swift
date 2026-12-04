import Synchronization
import NIOCore
import IMActorWire

/// The physical reply socket owns this state. A grant poll can inspect it
/// without entering the channel EventLoop or retaining the channel.
package final class IMReplyChannelState: Sendable {
    @TaskLocal package static var current: IMReplyChannelState?
    private let value = Atomic<UInt8>(0)
    package var blocked: Bool { value.load(ordering: .acquiring) == 1 }
    package var closed: Bool { value.load(ordering: .acquiring) == 2 }
    // Only the channel's EventLoop writes these transitions.
    package init() {}
    package func setWritable(_ yes: Bool) { value.store(yes ? 0 : 1, ordering: .releasing) }
    package func close() { value.store(2, ordering: .releasing) }
}

/// A message RPC can emit bounded parts before its terminal response. Only
/// the terminal frame settles the transport call and releases its credit.
package enum IMReplyParts {
    static let maximumCount = 16
    static let maximumBytes = 262_144

    @TaskLocal package static var send: (@Sendable (ByteBuffer) async throws -> Void)?
    @TaskLocal static var receive: (@Sendable (ByteBuffer) -> Bool)?

    package static func withReceiver<Value: Sendable>(
        _ consume: @escaping @Sendable (ByteBuffer) async throws -> Void,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let parts = AsyncStream<ByteBuffer>.makeStream(bufferingPolicy: .bufferingOldest(maximumCount))
        return try await withThrowingTaskGroup(of: Value?.self) { tasks in
            tasks.addTask {
                defer { parts.continuation.finish() }
                return try await $receive.withValue({ bytes in
                    switch parts.continuation.yield(bytes) {
                    case .enqueued, .terminated: return true
                    case .dropped: return false
                    @unknown default: return false
                    }
                }) { try await operation() }
            }
            tasks.addTask {
                for await bytes in parts.stream {
                    try Task.checkCancellation()
                    try await consume(bytes)
                }
                return nil
            }
            var final: Value?
            for try await value in tasks {
                if let value { final = value }
            }
            guard let final else { throw IMActorError.malformed }
            return final
        }
    }
}
