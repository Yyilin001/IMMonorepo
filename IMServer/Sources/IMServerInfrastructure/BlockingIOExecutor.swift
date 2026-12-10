import Foundation
import NIOPosix
import Synchronization

/// 供同步阻塞磁盘 I/O（`fsync`、`flock`、管道读取与目录操作）专用的后台 `NIOThreadPool`，
/// 避免占用定长的 Swift Concurrency 协作式线程池而饿死 Actor 消息回合与单活租约心跳。
enum BlockingIOPool {
    static let shared: NIOThreadPool = {
        let count = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let pool = NIOThreadPool(numberOfThreads: count)
        pool.start()
        return pool
    }()
}

/// 在专用 `NIOThreadPool` 上执行可抛错的同步阻塞文件系统或管道操作。
func runCancellableBlockingIO<Value: Sendable>(
    _ operation: @escaping @Sendable () throws -> Value
) async throws -> Value {
    try Task.checkCancellation()
    let value = try await BlockingIOPool.shared.runIfActive(operation)
    try Task.checkCancellation()
    return value
}

/// 在专用 `NIOThreadPool` 上执行不抛错的同步阻塞文件系统或管道操作（忽略取消以完成清理收尾）。
func runCancellableBlockingIO<Value: Sendable>(
    _ operation: @escaping @Sendable () -> Value
) async -> Value {
    do {
        return try await BlockingIOPool.shared.runIfActive { operation() }
    } catch {
        return operation()
    }
}

/// 子进程物理退出一次性屏障：父任务取消发送 `SIGKILL` 后，仍可无取消短路地等待内核回收子进程。
final class ProcessExitBarrier: Sendable {
    private struct State {
        var exited = false
        var waiter: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())

    func signal() {
        let waiter = state.withLock { current -> CheckedContinuation<Void, Never>? in
            current.exited = true
            let pending = current.waiter
            current.waiter = nil
            return pending
        }
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyExited = state.withLock { current -> Bool in
                if current.exited { return true }
                current.waiter?.resume()
                current.waiter = continuation
                return false
            }
            if alreadyExited {
                continuation.resume()
            }
        }
    }
}
