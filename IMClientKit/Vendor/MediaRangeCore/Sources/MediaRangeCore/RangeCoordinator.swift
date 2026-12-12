import Foundation

public enum RangeReadError: Error, Equatable, Sendable {
    case invalidRange, invalidResponse, closed
}

/// Adapters provide authenticated blocks. The coordinator never sees file paths,
/// HTTP credentials, or a database. The consumer controls the pace of reads.
public actor RangeCoordinator<Key: Hashable & Sendable> {
    public typealias Load = @Sendable (Range<Int64>) async throws -> Data
    public typealias Consume = @Sendable (Data) async throws -> Void
    private struct Block: Hashable {
        let key: Key
        let bytes: Range<Int64>
    }
    private struct Flight {
        let generation: UUID
        let task: Task<Void, Never>
        var readers: [UUID: CheckedContinuation<Data, any Error>]
    }
    private var active = [Block: Flight]()
    // A suspended consumer has no flight. Keep a read token so invalidation
    // also prevents that reader from scheduling the next block later.
    private var readers = [Key: Set<UUID>]()
    private var closed = false

    public init() {}
    var readerCount: Int { active.values.reduce(0) { $0 + $1.readers.count } }

    public func read(_ key: Key, range: Range<Int64>, length: Int64, blockSize: Int64,
                     priority: TaskPriority? = nil, load: @escaping Load, consume: Consume) async throws {
        guard !closed else { throw RangeReadError.closed }
        guard range.lowerBound >= 0, range.upperBound <= length, blockSize > 0,
              blockSize <= Int64(Int.max) else { throw RangeReadError.invalidRange }
        try Task.checkCancellation()
        let token = UUID()
        readers[key, default: []].insert(token)
        defer {
            readers[key]?.remove(token)
            if readers[key]?.isEmpty == true { readers.removeValue(forKey: key) }
        }
        var offset = range.lowerBound
        while offset < range.upperBound {
            try Task.checkCancellation()
            let start = offset - offset % blockSize
            let end = start + min(length - start, blockSize)
            let bytes = try await value(for: Block(key: key, bytes: start..<end), token: token,
                                        priority: priority, load: load)
            try Task.checkCancellation()
            guard !closed else { throw RangeReadError.closed }
            guard readers[key]?.contains(token) == true else { throw CancellationError() }
            let next = min(end, range.upperBound)
            let lower = bytes.startIndex + Int(offset - start)
            try await consume(bytes[lower..<(lower + Int(next - offset))])
            try Task.checkCancellation()
            guard readers[key]?.contains(token) == true else { throw CancellationError() }
            offset = next
        }
    }

    /// Cancel the calling task to drop just this speculative demand. The loader
    /// commits validated blocks, so a later read can reuse them from its store.
    public func prefetch(_ key: Key, range: Range<Int64>, length: Int64, blockSize: Int64,
                         load: @escaping Load) async throws {
        try await read(key, range: range, length: length, blockSize: blockSize, priority: .utility,
                       load: load, consume: { _ in })
    }

    private func value(for block: Block, token: UUID, priority: TaskPriority?, load: @escaping Load) async throws -> Data {
        // Drain a cancelled writer before allowing a new writer for the same block.
        while let flight = active[block], flight.readers.isEmpty {
            await flight.task.value
        }
        try Task.checkCancellation()
        guard !closed else { throw RangeReadError.closed }
        guard readers[block.key]?.contains(token) == true else { throw CancellationError() }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                if active[block] != nil {
                    active[block]?.readers[id] = waiter
                    return
                }
                let generation = UUID()
                let task = Task(priority: priority) {
                    do {
                        try Task.checkCancellation()
                        let data = try await load(block.bytes)
                        try Task.checkCancellation()
                        guard data.count == block.bytes.count else { throw RangeReadError.invalidResponse }
                        finish(block, generation, .success(data))
                    } catch { finish(block, generation, .failure(error)) }
                }
                active[block] = Flight(generation: generation, task: task, readers: [id: waiter])
            }
        } onCancel: {
            Task { await self.cancel(block, id) }
        }
    }

    private func cancel(_ block: Block, _ id: UUID) {
        guard let reader = active[block]?.readers.removeValue(forKey: id) else { return }
        if active[block]?.readers.isEmpty == true { active[block]?.task.cancel() }
        reader.resume(throwing: CancellationError())
    }

    private func finish(_ block: Block, _ generation: UUID, _ result: Result<Data, any Error>) {
        guard active[block]?.generation == generation,
              let flight = active.removeValue(forKey: block) else { return }
        for waiter in flight.readers.values { waiter.resume(with: result) }
    }

    public func invalidate(_ key: Key) async {
        readers.removeValue(forKey: key)
        await drain(active.filter { $0.key.key == key })
    }

    public func shutdown() async {
        closed = true
        readers.removeAll()
        await drain(active)
    }

    private func drain(_ flights: [Block: Flight]) async {
        for (block, flight) in flights where active[block]?.generation == flight.generation {
            flight.task.cancel()
            for id in flight.readers.keys { cancel(block, id) }
        }
        for flight in flights.values { await flight.task.value }
    }
}

/// Validate the wire representation before accepting a single byte of an
/// authenticated sparse object. A 200 response is never a partial response.
public enum PartialResponse {
    public static func validate(status: Int, contentRange: String?, contentEncoding: String?,
                                contentLength: Int64?, requested: Range<Int64>, total: Int64) throws {
        guard status == 206, requested.lowerBound >= 0, !requested.isEmpty, requested.upperBound <= total,
              contentRange == "bytes \(requested.lowerBound)-\(requested.upperBound - 1)/\(total)",
              (contentEncoding ?? "identity").lowercased() == "identity",
              contentLength == nil || contentLength == requested.upperBound - requested.lowerBound
        else { throw RangeReadError.invalidResponse }
    }
}
