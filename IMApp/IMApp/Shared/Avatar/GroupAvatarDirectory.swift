import Foundation
import IMClientKit
import IMCore
import Observation

/// 同一页面中，同一群的列表、标题和设置共用一次授权和一份头像。
/// 最后一行离开后只保留尚未到期的快照，撤权或到期时立即释放。
@MainActor @Observable
final class GroupAvatarDirectory {
    private final class Entry {
        weak var pipeline: AvatarPipeline?
        var viewers = 0
        var task: Task<Void, Never>?
        deinit { task?.cancel() }
    }

    @ObservationIgnored private var entries: [RoomID: Entry] = [:]
    private var values: [RoomID: AvatarPipeline.GroupSnapshot] = [:]

    func snapshot(_ room: RoomID, pipeline: AvatarPipeline) -> AvatarPipeline.GroupSnapshot? {
        guard let value = values[room], entries[room]?.pipeline === pipeline,
              !pipeline.isClosed, value.deadline > .now else { return nil }
        return value
    }

    func clear() {
        for entry in entries.values { entry.task?.cancel() }
        entries.removeAll()
        values.removeAll()
    }

    func observe(_ room: RoomID, pipeline: AvatarPipeline) async {
        guard !Task.isCancelled, !pipeline.isClosed else { return }
        let entry: Entry
        if let existing = entries[room], existing.pipeline === pipeline {
            entry = existing
        } else {
            if entries.count >= 64, let idle = entries.first(where: { $0.value.viewers == 0 })?.key {
                remove(idle)
            }
            remove(room)
            entry = Entry()
            entry.pipeline = pipeline
            entries[room] = entry
            entry.task = Task { [weak self, weak entry] in
                guard let token = try? await pipeline.groups.activate(roomID: room) else { return }
                if let updates = try? await pipeline.groups.invalidations(for: token) {
                    let signals = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    let listener = Task {
                        for await _ in updates { signals.continuation.yield(()) }
                        signals.continuation.finish()
                    }
                    var read: Task<Void, Never>?
                    signals.continuation.yield(())
                    for await _ in signals.stream {
                        read?.cancel()
                        guard !Task.isCancelled, let entry, self?.entries[room] === entry else { break }
                        self?.values[room] = nil
                        guard entry.viewers > 0 else { self?.remove(room); break }
                        read = Task { [weak self, weak entry] in
                            let expired = await Self.load(pipeline: pipeline, token: token, publish: { value in
                                guard let entry, self?.entries[room] === entry else { return }
                                self?.values[room] = value
                                if value == nil && entry.viewers == 0 { self?.remove(room) }
                            })
                            if expired && !Task.isCancelled { signals.continuation.yield(()) }
                        }
                    }
                    read?.cancel()
                    listener.cancel()
                    signals.continuation.finish()
                }
                await pipeline.groups.deactivate(token)
            }
        }
        entry.viewers += 1
        defer {
            entry.viewers -= 1
            if entry.viewers == 0, entries[room] === entry,
               snapshot(room, pipeline: pipeline) == nil || entries.count > 64 {
                remove(room)
            }
        }
        // SwiftUI 取消行任务时释放引用。多个观察者不会相互取消。
        let lifetime = AsyncStream<Void>.makeStream()
        defer { lifetime.continuation.finish() }
        for await _ in lifetime.stream {}
    }

    /// 到期后由观察任务清除快照，再根据是否仍有可见行决定续期。
    private static func load(pipeline: AvatarPipeline, token: GroupAvatarActivation,
                             publish: (AvatarPipeline.GroupSnapshot?) -> Void) async -> Bool {
        var retries = AvatarRetrySchedule()
        var failures = 0
        while !Task.isCancelled {
            do {
                // 服务端展示授权提供 128 像素头像，各尺寸共享解码结果。
                let value = try await pipeline.groupSnapshot(activation: token, pixels: 128)
                try Task.checkCancellation()
                publish(value)
                failures = 0
                let retry = retries.next(retryAt: value.avatarRetryAt, deadline: value.deadline)
                try await ContinuousClock().sleep(until: retry ?? value.deadline)
                if value.deadline <= .now { return true }
            } catch {
                guard !Task.isCancelled else { return false }
                publish(nil)
                failures += 1
                guard failures < 5 else { return false }
                do { try await Task.sleep(for: .seconds(1 << failures)) }
                catch { return false }
            }
        }
        return false
    }

    private func remove(_ room: RoomID) {
        entries.removeValue(forKey: room)?.task?.cancel()
        values[room] = nil
    }
}
