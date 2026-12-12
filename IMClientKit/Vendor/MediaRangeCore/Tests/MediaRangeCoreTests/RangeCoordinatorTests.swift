import Foundation
import Testing
@testable import MediaRangeCore

private actor Collector {
    var values = Data()
    var calls = [Range<Int64>]()
    private var gate: CheckedContinuation<Void, Never>?
    func append(_ data: Data) { values.append(data) }
    func read(_ range: Range<Int64>, pause: Bool = false) async -> Data {
        calls.append(range)
        if pause { await withCheckedContinuation { gate = $0 } }
        return Data(range.map(UInt8.init))
    }
    func release() { gate?.resume(); gate = nil }
}

@Test func gapsNormalizeAndClip() {
    let set = FragmentSet([.init(start: 8, end: 9), .init(start: 3, end: 6), .init(start: 1, end: 4)])
    #expect(set.missing(in: 0..<10) == [0..<1,6..<8,9..<10])
    #expect(set.missing(in: 3..<5).isEmpty)
    #expect(set.missing(in: 7..<7).isEmpty)
    #expect(set.missing(in: 9..<11) == [9..<11])
}

@Test func orderedClippedReadAndShortTail() async throws {
    let coordinator = RangeCoordinator<String>(), record = Collector()
    try await coordinator.read("id", range: 2..<9, length: 9, blockSize: 4,
        load: { await record.read($0) }, consume: { await record.append($0) })
    #expect(await record.calls == [0..<4, 4..<8, 8..<9])
    #expect(await record.values == Data(2..<9))
    await coordinator.shutdown()
    await #expect(throws: RangeReadError.closed) {
        try await coordinator.read("id", range: 2..<9, length: 9, blockSize: 4,
            load: { _ in Data() }, consume: { _ in })
    }
}

@Test func concurrentReadersShareOnlyTheOverlappingBlock() async throws {
    let coordinator = RangeCoordinator<Int>(), record = Collector()
    let first = Task {
        try await coordinator.prefetch(1, range: 0..<4, length: 8, blockSize: 4,
            load: { await record.read($0, pause: true) })
    }
    while await record.calls.isEmpty { await Task.yield() }
    let second = Task {
        try await coordinator.read(1, range: 2..<6, length: 8, blockSize: 4,
            load: { await record.read($0) }, consume: { await record.append($0) })
    }
    while await coordinator.readerCount < 2 { await Task.yield() }
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    await record.release()
    try await second.value
    #expect(await record.calls == [0..<4, 4..<8])
    #expect(await record.values == Data(2..<6))
}

@Test func responseValidationRejectsUnusableBytes() throws {
    func verify(_ status: Int, _ content: String, _ encoding: String?) throws {
        try PartialResponse.validate(status: status, contentRange: content, contentEncoding: encoding,
            contentLength: 2, requested: 1..<3, total: 4)
    }
    try verify(206,"bytes 1-2/4",nil)
    #expect(throws: RangeReadError.invalidResponse) { try verify(200,"bytes 1-2/4",nil) }
    #expect(throws: RangeReadError.invalidResponse) { try verify(206,"bytes 1-2/3",nil) }
    #expect(throws: RangeReadError.invalidResponse) { try verify(206,"bytes 1-2/4","gzip") }
}


@Test func invalidationWhileConsumerIsSuspendedStopsNextLoad() async throws {
    let coordinator = RangeCoordinator<Int>(), record = Collector(), gate = Collector()
    let reader = Task {
        try await coordinator.read(1, range: 0..<8, length: 8, blockSize: 4,
            load: { await record.read($0) }, consume: { _ in _ = await gate.read(0..<1, pause: true) })
    }
    while await gate.calls.isEmpty { await Task.yield() }
    await coordinator.invalidate(1)
    try await coordinator.prefetch(1, range: 0..<2, length: 8, blockSize: 4, load: { await record.read($0) })
    await gate.release()
    await #expect(throws: CancellationError.self) { try await reader.value }
    #expect(await record.calls == [0..<4, 0..<4])
}
