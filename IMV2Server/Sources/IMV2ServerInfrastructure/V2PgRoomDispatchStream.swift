import IMV2ServerContracts

extension V2PgLogicalConnection {
    /// Batches committed facts across transactions. The handler must return
    /// only after the facts are durably projected or retained for paged delivery.
    /// An error in any chunk leaves the source position untouched.
    package nonisolated(nonsending) func consumeCommittedRoomFacts(
        startingAt position: UInt64, concurrentWriters: Int = 1,
        persist: @Sendable ([V2RoomDispatchFact]) async throws -> Void
    ) async throws {
        let factLimit = PostgresV2RoomCDCDelivery.maximumFactsPerTransaction * min(4, max(1, concurrentWriters))
        let batchDelay = Duration.milliseconds(concurrentWriters > 1 ? 16 : 8)
        let feedbackDelay = Duration.seconds(1)
        var decoder = V2PgOutputRoomDispatchDecoder()
        var queue: [V2RoomDispatchFact] = []
        queue.reserveCapacity(factLimit)
        var received = position
        var confirmed = position
        var flushAt: ContinuousClock.Instant?
        var feedbackAt = ContinuousClock.now + feedbackDelay

        while true {
            try Task.checkCancellation()
            let deadline = min(flushAt ?? feedbackAt, feedbackAt)
            var replyRequested = false
            if .now < deadline, let frame = try await readFrame(until: deadline) {
                switch try decoder.decodeCopyData(frame) {
                case .keepalive(let reply): replyRequested = reply
                case .changes(let commits):
                    for commit in commits where commit.endLSN > confirmed {
                        // INSERT order in WAL is a physical detail. A single
                        // room can have several facts in a committed SQL batch.
                        queue.append(contentsOf: commit.facts.sorted { $0.position < $1.position })
                        received = commit.endLSN
                        if flushAt == nil { flushAt = .now + batchDelay }
                    }
                }
            }
            let now = ContinuousClock.now
            if let batchDeadline = flushAt,
               queue.count >= factLimit || batchDeadline <= now || feedbackAt <= now || replyRequested {
                for offset in stride(from: 0, to: queue.count, by: factLimit) {
                    try await persist(Array(queue[offset..<min(offset + factLimit, queue.count)]))
                }
                queue.removeAll(keepingCapacity: true)
                confirmed = received
                try await confirm(through: confirmed, deadline: .now + .seconds(5))
                // Flushes include empty, committed heartbeat transactions.
                flushAt = nil
                feedbackAt = .now + feedbackDelay
            } else if replyRequested || feedbackAt <= now {
                try await confirm(through: confirmed, deadline: .now + .seconds(5))
                feedbackAt = .now + feedbackDelay
            }
        }
    }

}
