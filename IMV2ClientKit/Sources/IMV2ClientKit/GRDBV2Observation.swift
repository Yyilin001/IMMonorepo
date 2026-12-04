import Foundation
import GRDB

extension DatabasePool {
    /// Snapshots can coalesce. Consumers always receive the latest distinct value.
    func v2Values<Value: Equatable & Sendable>(_ read: @escaping @Sendable (Database) throws -> Value)
        -> AsyncThrowingStream<Value, any Error> {
        v2Observe(read, transform: { $0 })
    }

    /// Schedulers re-read the database after a change and do not need the snapshot itself.
    func v2Changes<Value: Equatable & Sendable>(_ read: @escaping @Sendable (Database) throws -> Value)
        -> AsyncThrowingStream<Void, any Error> {
        v2Observe(read, transform: { _ in () })
    }

    private func v2Observe<Value: Equatable & Sendable, Element: Sendable>(
        _ read: @escaping @Sendable (Database) throws -> Value,
        transform: @escaping @Sendable (Value) -> Element
    ) -> AsyncThrowingStream<Element, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    let observation = ValueObservation.tracking(read).removeDuplicates()
                    for try await value in observation.values(in: self, bufferingPolicy: .bufferingNewest(1)) {
                        continuation.yield(transform(value))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func v2RetrySchedule(nextTimestamp: @escaping @Sendable (Database) throws -> Double?) -> V2CommandRetrySchedule {
        .init(nextAttemptAt: {
            try await self.read { try nextTimestamp($0).map(Date.init(timeIntervalSince1970:)) }
        }, updates: { self.v2Changes(nextTimestamp) })
    }
}
