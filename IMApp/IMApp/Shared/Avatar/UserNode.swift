import Foundation
import IMClientKit
import IMCore
import Observation

/// 同一账号、展示范围和资料键只持有一个节点。消息正文不持有可变资料。
@MainActor @Observable
final class UserNode {
    let key: ProfileViewLookupKey
    private var displayedName: String?
    private var displayedIdentity: PublicIdentity?
    private var displayedImage: SendableImage?
    private(set) var localImage: SendableImage?
    @ObservationIgnored private var mediaID: MediaID?
    @ObservationIgnored private var localRead: Task<Void, Never>?

    // iOS 恢复进程时，首次绘制可能早于到期任务。
    private var expired: Bool { live.map { $0.deadline <= .now } ?? false }
    var nickname: String? {
        let value = displayedName
        return expired ? local?.name : value
    }
    var identity: PublicIdentity? {
        let value = displayedIdentity
        return expired ? local?.identity : value
    }
    var image: SendableImage? {
        let value = displayedImage
        return localImage ?? (expired ? nil : value)
    }
    private(set) var local: LocalProfileDisplaySnapshot.Value?

    @ObservationIgnored private weak var pipeline: AvatarPipeline?
    @ObservationIgnored private weak var scope: AuthorPresentationPageScope?
    @ObservationIgnored private var live: AvatarPipeline.Snapshot?
    @ObservationIgnored private var viewers: [Int: Int] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    init(key: ProfileViewLookupKey, scope: AuthorPresentationPageScope, pipeline: AvatarPipeline, pixels: Int?) {
        self.key = key
        self.scope = scope
        self.pipeline = pipeline
        let snapshot = scope.initialSnapshot(key: key, pixels: pixels, pipeline: pipeline)
        let directory = pipeline.localDisplay
        let value = directory?.value(for: key)
        local = value
        displayedName = directory == nil ? snapshot?.name : value?.name
        displayedIdentity = directory == nil ? snapshot?.identity : value?.identity
        displayedImage = directory == nil ? snapshot?.image : nil
        let id = directory?.avatarMediaID(for: key)
        mediaID = id
        localImage = id.flatMap { pipeline.localImages.cached($0) }
        live = snapshot
        scheduleExpiry(snapshot?.deadline)
    }

    deinit {
        worker?.cancel()
        localRead?.cancel()
        expiry?.cancel()
    }

    /// 只写实际变化的字段，避免修改备注时唤醒只读图片的视图。
    func updateDisplay() {
        let directory = pipeline?.isClosed == false ? pipeline?.localDisplay : nil
        let value = directory?.value(for: key)
        let allowed = pipeline?.isClosed == false
        let current = allowed && live.map({ $0.deadline > .now }) == true ? live : nil
        let name = directory == nil ? current?.name : value?.name
        let profile = directory == nil ? current?.identity : value?.identity
        let pixels = directory == nil ? current?.image : nil
        updateLocalImage(directory?.avatarMediaID(for: key))
        if local != value { local = value }
        if displayedName != name { displayedName = name }
        if displayedIdentity != profile { displayedIdentity = profile }
        if displayedImage?.image !== pixels?.image { displayedImage = pixels }
    }

    private func updateLocalImage(_ id: MediaID?) {
        if mediaID != id {
            localRead?.cancel()
            localRead = nil
            mediaID = id
            localImage = id.flatMap { pipeline?.localImages.cached($0) }
        }
        guard let id, let pipeline, !pipeline.isClosed else { return }
        if let image = pipeline.localImages.cached(id) {
            if localImage?.image !== image.image { localImage = image }
        } else if localImage == nil, localRead == nil, (requestedSize ?? 0) > 0 {
            localRead = Task { [weak self] in
                let image = await pipeline.localImages.load(id)
                guard !Task.isCancelled, let self, self.mediaID == id, !pipeline.isClosed else { return }
                if self.localImage == nil { self.localImage = image }
                self.localRead = nil
            }
        }
    }

    private func publish(_ value: AvatarPipeline.Snapshot?) {
        live = value
        updateDisplay()
        scheduleExpiry(value?.deadline)
    }

    private func scheduleExpiry(_ deadline: ContinuousClock.Instant?) {
        expiry?.cancel()
        guard let deadline else { expiry = nil; return }
        expiry = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, self?.live?.deadline == deadline else { return }
            self?.publish(nil)
        }
    }

    func invalidate() {
        publish(nil)
        restart()
    }

    /// 多行合并为一次可见兴趣。纯名称读取不下载图片。
    func observe(pixels: Int?) async {
        guard !Task.isCancelled else { return }
        let size = pixels.map { max(192, $0) } ?? 0
        let old = requestedSize
        viewers[size, default: 0] += 1
        if old != requestedSize { updateLocalImage(mediaID) }
        if old != requestedSize { restart() }
        defer {
            let old = requestedSize
            if viewers[size] == 1 { viewers.removeValue(forKey: size) }
            else { viewers[size, default: 1] -= 1 }
            if old != requestedSize { restart() }
            if viewers.isEmpty { refreshIdle() }
        }
        let lifetime = AsyncStream<Void>.makeStream()
        defer { lifetime.continuation.finish() }
        for await _ in lifetime.stream {}
    }

    // 离屏后只能保留页面仍在跟踪的快照。
    func refreshIdle() {
        guard viewers.isEmpty, let scope, let pipeline else { return }
        publish(scope.initialSnapshot(key: key, pixels: 192, pipeline: pipeline))
    }

    private var requestedSize: Int? { viewers.keys.max() }

    private func restart() {
        worker?.cancel()
        worker = nil
        generation = UUID()
        guard let size = requestedSize, let scope, scope.activation != nil,
              let pipeline, !pipeline.isClosed else { return }
        let id = generation
        worker = Task { [weak self] in
            await self?.load(scope: scope, pipeline: pipeline, pixels: size == 0 ? nil : size, id: id)
        }
    }

    private func load(scope: AuthorPresentationPageScope, pipeline: AvatarPipeline, pixels: Int?, id: UUID) async {
        guard let (activation, interest) = try? await scope.retain(key, pipeline: pipeline) else { return }
        var failures = 0, retries = AvatarRetrySchedule()
        while !Task.isCancelled && generation == id && failures < 5 {
            do {
                let value = try await scope.snapshot(key: key, activation: activation, pipeline: pipeline, pixels: pixels)
                guard !Task.isCancelled, generation == id, scope.activation == activation else { break }
                publish(value)
                failures = 0
                if let value {
                    let retry = retries.next(retryAt: value.avatarRetryAt, deadline: value.deadline)
                    try await ContinuousClock().sleep(until: retry ?? value.deadline)
                    if value.deadline <= .now { retries = .init() }
                } else {
                    try await Task.sleep(for: .seconds(30))
                }
            } catch is CancellationError {
                break
            } catch ProfilePresentationError.inactive {
                break
            } catch ProfilePresentationError.throttled(let retryAfter) {
                let delay = retryAfter.isFinite ? min(315_576_000, max(0.1, retryAfter)) : 1
                try? await Task.sleep(for: .seconds(delay))
            } catch {
                failures += 1
                try? await Task.sleep(for: .seconds(1 << failures))
            }
        }
        await pipeline.profiles.releaseVisibleInterest(interest)
    }
}

/// 节点由使用它的视图持有。弱引用索引不随历史消息数量常驻增长。
@MainActor
final class UserDirectory {
    private struct Key: Hashable {
        let scope: UUID
        let profile: ProfileViewLookupKey
    }
    private final class Entry {
        weak var node: UserNode?
        init(_ node: UserNode) { self.node = node }
    }
    private var entries: [Key: Entry] = [:]
    private var pruneAt = 64

    func node(for key: ProfileViewLookupKey, scope: AuthorPresentationPageScope,
              pipeline: AvatarPipeline, pixels: Int?) -> UserNode {
        let id = Key(scope: scope.directoryID, profile: key)
        if let existing = entries[id]?.node { return existing }
        if entries.count >= pruneAt {
            entries = entries.filter { $0.value.node != nil }
            pruneAt = max(64, entries.count * 2)
        }
        let node = UserNode(key: key, scope: scope, pipeline: pipeline, pixels: pixels)
        entries[id] = Entry(node)
        return node
    }

    func updateDisplay() {
        for entry in entries.values { entry.node?.updateDisplay() }
    }

    func imageAvailable(for profile: ProfileViewLookupKey) {
        for (key, entry) in entries where key.profile.userID == profile.userID { entry.node?.updateDisplay() }
    }

    func refreshIdle(_ key: ProfileViewLookupKey, scope: AuthorPresentationPageScope) {
        entries[Key(scope: scope.directoryID, profile: key)]?.node?.refreshIdle()
    }

    func invalidate(scope: UUID, matching: (ProfileViewLookupKey) -> Bool = { _ in true }) {
        for (key, entry) in entries where key.scope == scope && matching(key.profile) {
            entry.node?.invalidate()
        }
    }

    func close() {
        for entry in entries.values { entry.node?.invalidate() }
        entries.removeAll()
    }
}
