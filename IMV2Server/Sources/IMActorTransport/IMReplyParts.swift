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
    // A message batch can complete one room at a time. The streaming sender,
    // receiver and business batch all use this same bound.
    package static let maximumCount = 32
    static let maximumBytes = 262_144

    /// Only the bounded receipt consumer uses this preference. Room tasks and
    /// authorization continue on their own executors.
    final class LoopExecutor: TaskExecutor {
        let loop: any EventLoop
        init(_ loop: any EventLoop) { self.loop = loop }
        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            loop.execute { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }
    }
    package typealias Sample = @Sendable (String, ContinuousClock.Instant, ContinuousClock.Instant) -> Void
    package struct Sender: Sendable {
        package let executor: (any TaskExecutor)?
        package let write: @Sendable (ByteBuffer, Sample?) async throws -> Void
        package init(executor: (any TaskExecutor)? = nil,
            write: @escaping @Sendable (ByteBuffer, Sample?) async throws -> Void) {
            self.executor = executor; self.write = write
        }
    }
    @TaskLocal package static var send: Sender?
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
