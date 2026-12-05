import Foundation
import Synchronization
import Testing
@testable import IMActorContracts

@Suite(.serialized)
struct SendPathTraceTests {
    @Test("Disabling tracing removes collection and ignores already created traces")
    func disabledCollection() {
        let count = Mutex(0)
        SendPathTrace.installSink { _ in count.withLock { $0 += 1 } }
        let trace = SendPathTrace(operations: [], segment: "gateway")
        #expect(SendPathTrace.enabled)
        SendPathTrace.installSink(nil)
        #expect(!SendPathTrace.enabled)
        #expect(!SendPathTrace.shouldCollect(operations: ["03000000-0000-0000-0000-000000000001"]))
        trace.finish()
        #expect(count.withLock { $0 } == 0)
    }
    @Test("handoff boundaries remain zero-duration points after queue normalization")
    func handoffBoundaries() throws {
        let snapshots = Mutex<[SendPathTrace.Snapshot]>([])
        let operation = UUID().uuidString
        SendPathTrace.installSink { value in
            if value.operations == [operation] { snapshots.withLock { $0.append(value) } }
        }
        defer { SendPathTrace.installSink(nil) }
        let trace = SendPathTrace(operations: [operation], segment: "room_actor")
        trace.record("room_queue_wait", from: .now - .milliseconds(100))
        trace.mark("dispatch")
        trace.mark("entered")
        trace.finish()
        let value = try #require(snapshots.withLock { $0.first })
        let dispatch = try #require(value.spans.first { $0.stage == "dispatch" })
        let entered = try #require(value.spans.first { $0.stage == "entered" })
        #expect(dispatch.durationMilliseconds == 0 && entered.durationMilliseconds == 0)
        #expect(dispatch.startMilliseconds >= 100)
        #expect(entered.startMilliseconds >= dispatch.startMilliseconds)
    }
    @Test("repeated sink delivery remains safe in optimized builds")
    func repeatedSinkDelivery() {
        let count = Mutex(0)
        SendPathTrace.installSink { _ in count.withLock { $0 += 1 } }
        defer { SendPathTrace.installSink(nil) }
        for _ in 0..<20_000 {
            SendPathTrace(operations: [], segment: "gateway").finish()
        }
        #expect(count.withLock { $0 } == 20_000)
    }
    @Test("diagnostic spans are bounded and a trace finishes exactly once")
    func boundedCompletion() throws {
        let snapshots = Mutex<[SendPathTrace.Snapshot]>([])
        let operation = UUID().uuidString
        SendPathTrace.installSink { value in
            if value.operations == [operation] { snapshots.withLock { $0.append(value) } }
        }
        defer { SendPathTrace.installSink(nil) }
        let trace = SendPathTrace(operations: [], segment: "gateway")
        trace.setOperation(operation)
        let start = ContinuousClock.now - .milliseconds(200)
        for _ in 0..<256 { trace.record("test", from: start) }
        trace.finish(); trace.finish()
        trace.record("late", from: start)
        let observed = snapshots.withLock { $0 }
        #expect(observed.count == 1)
        let value = try #require(observed.first)
        #expect(value.operations == [operation])
        #expect(value.spans.count == 128)
        #expect(value.spans.allSatisfy { $0.durationMilliseconds >= 0 })
        #expect(value.durationMilliseconds >= 200)
        #expect(value.spans.first?.startMilliseconds == 0)
    }
    @Test("stable operation sampling agrees across segments and rejects slow unsampled traces")
    func stableSampling() throws {
        let selected = "03000000-0000-0000-0000-000000000001"
        let skipped = "04000000-0000-0000-0000-000000000001"
        #expect(SendPathTrace.Collection.sampledOperations.includes([selected]))
        #expect(!SendPathTrace.Collection.sampledOperations.includes([skipped]))
        #expect(!SendPathTrace.Collection.sampledOperations.includes(["invalid"]))
        #expect(SendPathTrace.Collection.sampledOperations.includes([skipped, selected]))
        let snapshots = Mutex<[SendPathTrace.Snapshot]>([])
        SendPathTrace.installSink({ value in snapshots.withLock { $0.append(value) } },
                                  collection: .sampledOperations)
        defer { SendPathTrace.installSink(nil) }
        #expect(SendPathTrace.shouldCollect(operations: [selected]))
        #expect(!SendPathTrace.shouldCollect(operations: [skipped]))
        for operation in [selected, skipped] {
            let gateway = SendPathTrace(operations: [], segment: "gateway")
            gateway.mark("before_decode")
            gateway.setOperation(operation)
            gateway.record("slow", from: .now - .seconds(1))
            gateway.finish()
            let room = SendPathTrace(operations: [operation], segment: "room_actor")
            room.record("slow", from: .now - .seconds(1))
            room.finish()
        }
        let values = snapshots.withLock { $0 }
        #expect(values.count == 2)
        #expect(values.allSatisfy { $0.operations == [selected] })
        #expect(values.first?.spans.first?.stage == "before_decode")
    }

}
