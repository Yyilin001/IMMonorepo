#if VolatileSendBenchmark
import Foundation
import Synchronization
import IMServerApplication

/// The native runner publishes the barrier only after every sender's warmup receipt.
/// Checking the filesystem is restricted to a cache miss, never the normal warm path.
enum VolatileBenchmarkFixture {
    static let barrier = ProcessInfo.processInfo.environment["IM_VOLATILE_BARRIER_PATH"]
    private static let coldLookupAudit = Mutex<FileHandle?>({
        guard let path = ProcessInfo.processInfo.environment["IM_VOLATILE_COLD_LOOKUPS"],
              FileManager.default.createFile(atPath: path, contents: nil) else { return nil }
        return FileHandle(forWritingAtPath: path)
    }())

    /// A warmed send requires no room-owner read. Refuse a diagnostic cache miss
    /// before SQL, and count it even when the caller retries or never receives a reply.
    static func requirePreparedRoute() throws {
        guard let barrier else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        guard FileManager.default.fileExists(atPath: barrier) else { return }
        let row = Data("\(Int64(Date().timeIntervalSince1970 * 1_000))\n".utf8)
        coldLookupAudit.withLock { try? $0?.write(contentsOf: row) }
        throw PolicyAuthorizationLifecycleError.invalidTarget
    }
    static func requireWarmup() throws {
        guard let barrier, !FileManager.default.fileExists(atPath: barrier) else {
            throw PolicyAuthorizationLifecycleError.invalidTarget
        }
    }
}
#endif
