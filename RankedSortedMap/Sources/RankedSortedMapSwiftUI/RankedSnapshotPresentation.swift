import Foundation
import Observation
import RankedSortedMap
#if os(iOS) || os(tvOS) || os(visionOS)
import QuartzCore
#endif

/// 不可变列表展示快照，配合 `RankedSnapshotPresentation` 使用。
public struct RankedListSnapshot<
    Key: Equatable & Sendable,
    ID: Hashable & Sendable,
    Element: Equatable & Sendable
>: Equatable, Sendable {
    public let key: Key?
    public let rows: RankedSnapshotRows<ID, Element>
    public let hasMore: Bool

    public static var empty: Self {
        Self(key: nil, rows: .empty, hasMore: false)
    }

    public init(key: Key?, rows: RankedSnapshotRows<ID, Element>, hasMore: Bool = false) {
        self.key = key
        self.rows = rows
        self.hasMore = hasMore
    }
}

/// 按帧合并提交驱动器：同一显示周期内多次提交只触发一次 UI 刷新，空闲时自动暂停。
@MainActor
public final class RankedFrameDriver: NSObject {
    #if os(iOS) || os(tvOS) || os(visionOS)
    private var link: CADisplayLink?
    #else
    private var scheduledTask: Task<Void, Never>?
    #endif
    private var onFrame: (@MainActor () -> Void)?
    private let automatic: Bool

    public init(automatic: Bool = true) {
        self.automatic = automatic
    }

    public var hasPendingFrame: Bool {
        onFrame != nil
    }

    public func requestFrame(_ action: @escaping @MainActor () -> Void) {
        onFrame = action
        guard automatic else { return }
        #if os(iOS) || os(tvOS) || os(visionOS)
        if link == nil {
            let next = CADisplayLink(target: self, selector: #selector(handleDisplayLink))
            next.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            next.add(to: .main, forMode: .common)
            link = next
        }
        link?.isPaused = false
        #else
        if scheduledTask == nil {
            scheduledTask = Task { @MainActor [weak self] in
                await Task.yield()
                self?.scheduledTask = nil
                self?.commitFrame()
            }
        }
        #endif
    }

    #if os(iOS) || os(tvOS) || os(visionOS)
    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        commitFrame()
    }
    #endif

    public func commitFrame() {
        let action = onFrame
        onFrame = nil
        #if os(iOS) || os(tvOS) || os(visionOS)
        link?.isPaused = true
        #else
        scheduledTask?.cancel()
        scheduledTask = nil
        #endif
        action?()
    }

    public func stop() {
        #if os(iOS) || os(tvOS) || os(visionOS)
        link?.invalidate()
        link = nil
        #else
        scheduledTask?.cancel()
        scheduledTask = nil
        #endif
        onFrame = nil
    }
}

/// 通用的 SwiftUI 列表快照状态机：
///
/// - 使用 `AsyncStream(bufferingPolicy: .bufferingNewest(1))` 合并高频输入；
/// - 正常浏览态走 `.direct` 零拷贝直通；
/// - 滚动冻结态走 `.frozen`，成员未增删时 `O(1)` 复用顺序并实时更新行内容；
/// - 带过滤条件时在后台构造 `.materialized` 结果，并通过 `RankedFrameDriver` 按帧提交。
@MainActor
@Observable
public final class RankedSnapshotPresentation<
    Key: Equatable & Sendable,
    ID: Hashable & Sendable,
    Element: Equatable & Sendable
> {
    public struct Input: Sendable {
        public let key: Key
        public let collection: RankedCollection<ID, Element>
        public let filter: (@Sendable (Element) -> Bool)?

        public init(
            key: Key,
            collection: RankedCollection<ID, Element>,
            filter: (@Sendable (Element) -> Bool)? = nil
        ) {
            self.key = key
            self.collection = collection
            self.filter = filter
        }
    }

    public private(set) var snapshot: RankedListSnapshot<Key, ID, Element> = .empty
    public private(set) var isOrderFrozen = false
    @ObservationIgnored public private(set) var stagedCount = 0

    @ObservationIgnored private let frames: RankedFrameDriver
    @ObservationIgnored private let isSameList: @Sendable (Key, Key?) -> Bool
    @ObservationIgnored private var orderGeneration: UInt64 = 0
    @ObservationIgnored private var latestInput: Input?
    @ObservationIgnored private var continuation: AsyncStream<Input>.Continuation?
    @ObservationIgnored private var pending: RankedListSnapshot<Key, ID, Element>?
    @ObservationIgnored private var session: UUID?

    public init(
        frames: RankedFrameDriver = .init(),
        isSameList: @escaping @Sendable (Key, Key?) -> Bool = { _, _ in true }
    ) {
        self.frames = frames
        self.isSameList = isSameList
    }

    public func submit(_ next: Input) {
        if !isSameList(next.key, latestInput?.key) {
            isOrderFrozen = false
            invalidateOrder()
        }
        latestInput = next
        continuation?.yield(next)
    }

    /// 切换滚动冻结态：离开顶部时冻结排序，回到顶部后立即恢复最新排序。
    public func setOrderFrozen(_ frozen: Bool) {
        guard frozen != isOrderFrozen else { return }
        isOrderFrozen = frozen
        invalidateOrder()
        if let latestInput {
            continuation?.yield(latestInput)
        }
    }

    private func invalidateOrder() {
        orderGeneration &+= 1
        pending = nil
    }

    /// 长生命周期消费者；页面存活期间通过 `.task { await presentation.run() }` 驱动。
    public func run() async {
        let token = UUID()
        session = token
        let channel = AsyncStream<Input>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation?.finish()
        continuation = channel.continuation
        if let latestInput {
            channel.continuation.yield(latestInput)
        }
        defer {
            channel.continuation.finish()
            if session == token {
                continuation = nil
                pending = nil
                session = nil
                frames.stop()
            }
        }

        for await next in channel.stream {
            guard !Task.isCancelled else { return }
            guard isSameList(next.key, latestInput?.key) else { continue }
            let generation = orderGeneration
            let previous = isOrderFrozen ? (pending ?? snapshot) : nil
            let sameListCheck = isSameList

            let built: RankedListSnapshot<Key, ID, Element>? = await Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil }
                if let filter = next.filter {
                    var filtered: [Element] = []
                    for (idx, item) in next.collection.enumerated() {
                        if idx.isMultiple(of: 100), Task.isCancelled { return nil }
                        if filter(item) {
                            filtered.append(item)
                        }
                    }
                    return RankedListSnapshot(key: next.key, rows: .init(filtered), hasMore: false)
                }
                if let previous, sameListCheck(next.key, previous.key) {
                    let frozen = RankedSnapshotRows.freezing(previous: previous.rows, next: next.collection)
                    return RankedListSnapshot(key: next.key, rows: frozen, hasMore: next.collection.hasMore)
                }
                return RankedListSnapshot(
                    key: next.key,
                    rows: .direct(next.collection),
                    hasMore: next.collection.hasMore
                )
            }.value

            guard !Task.isCancelled, session == token else { return }
            guard generation == orderGeneration, let ready = built else { continue }
            pending = ready
            stagedCount &+= 1
            frames.requestFrame { [weak self] in self?.commitFrame() }
        }
    }

    private func commitFrame() {
        guard let pending else { return }
        self.pending = nil
        snapshot = pending
        if pending.rows.isEmpty && isOrderFrozen {
            setOrderFrozen(false)
        }
    }
}
