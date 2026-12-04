#if VolatileSendBenchmark
@preconcurrency import Dispatch
import Foundation
import Synchronization

/// Completion-second histograms shared by the pressure runner. 1001 is the overflow bucket.
enum V2VolatileSendTiming {
    private struct State {
        var second = 0
        var counts = Array(repeating: 0, count: 5 * 1002)
    }
    private static let state = Mutex(State())
    private static let output: FileHandle? = {
        guard let path = ProcessInfo.processInfo.environment["IMV2_VOLATILE_TIMINGS"],
              FileManager.default.createFile(atPath: path, contents: nil) else { return nil }
        return FileHandle(forWritingAtPath: path)
    }()
    private static let writer = DispatchQueue(label: "imv2.benchmark.histograms")
    // Linux libdispatch lacks Sendable annotations. The source is configured
    // once before publication and its handler accesses counts under the mutex.
    private static let timer: DispatchSourceTimer = {
        let t = DispatchSource.makeTimerSource(queue: writer)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { state.withLock { rotate(&$0, to: Int(Date().timeIntervalSince1970)) } }
        t.resume()
        return t
    }()
    private static func rotate(_ value: inout State, to second: Int) {
        guard value.second != second else { return }
        if value.second != 0 && value.counts.contains(where: { $0 != 0 }) {
            let finished = value
            writer.async {
                let rows = (0..<5).map { index in
                    let bins = (0..<1002).compactMap { bin -> String? in
                        let n = finished.counts[index * 1002 + bin]
                        return n == 0 ? nil : "\(bin):\(n)"
                    }.joined(separator: ",")
                    return bins.isEmpty ? "-" : bins
                }
                try? output?.write(contentsOf: Data(("\(finished.second) " + rows.joined(separator: " ") + "\n").utf8))
            }
        }
        value = State(second: second)
    }
    static func record(_ start: ContinuousClock.Instant, admission: ContinuousClock.Instant,
                       result: ContinuousClock.Instant, end: ContinuousClock.Instant, successfulOriginalSend: Bool) {
        _ = timer
        func bucket(_ a: ContinuousClock.Instant, _ b: ContinuousClock.Instant) -> Int {
            let d = (b-a).components
            // Upper-edge bucket in milliseconds, including the 100 ms SLO boundary.
            return min(1001, max(0, Int(d.seconds)*1000 + Int((d.attoseconds + 999_999_999_999_999)/1_000_000_000_000_000)))
        }
        let total = bucket(start,end), front = bucket(start,admission), core = bucket(admission,result), ack = bucket(result,end)
        state.withLock {
            rotate(&$0, to: Int(Date().timeIntervalSince1970))
            $0.counts[total] += 1
            $0.counts[1002+front] += 1
            $0.counts[2004+core] += 1
            $0.counts[3006+ack] += 1
            if successfulOriginalSend { $0.counts[4008+total] += 1 }
        }
    }
}
#endif
