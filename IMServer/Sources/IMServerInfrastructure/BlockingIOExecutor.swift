import Foundation

/// 在后台优先级执行同步阻塞的文件系统或子进程操作：
/// 脱离调用者 Actor 隔离，同时通过 `withTaskCancellationHandler` 将父任务取消传播到内部任务。
func runCancellableBlockingIO<Value: Sendable>(
    priority: TaskPriority = .utility,
    _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let task = Task.detached(priority: priority, operation: operation)
    return try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
}

/// 在后台优先级执行不抛错的阻塞操作，并传播父任务取消。
func runCancellableBlockingIO<Value: Sendable>(
    priority: TaskPriority = .utility,
    _ operation: @escaping @Sendable () async -> Value
) async -> Value {
    let task = Task.detached(priority: priority, operation: operation)
    return await withTaskCancellationHandler {
        await task.value
    } onCancel: {
        task.cancel()
    }
}
