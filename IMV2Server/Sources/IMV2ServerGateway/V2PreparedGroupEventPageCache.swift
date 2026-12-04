import IMV2ServerContracts
import Foundation
import IMV2Compression
import IMV2Core
import Synchronization

/// 已完成序列化的群事件分页载荷的有界进程内缓存。
///
/// 授权与游标可见性仍由 `V2GroupEventLogStore` 负责，并对每次请求都执行。
/// 只有在存储返回了已授权的不可变分页之后才会命中该缓存，且缓存不保存任何身份或成员事实。
/// 当前协议把请求关联绑定到 TLS 帧头，使同一份 protobuf 载荷可以被共享，
/// 又不会削弱请求匹配的严格性。
public final class V2PreparedGroupEventPageCache: Sendable {
    /// 缓存配置。
    public struct Configuration: Equatable, Sendable {
        /// 最大条目数。
        public let maximumEntries: Int
        /// 最大字节数。
        public let maximumBytes: Int
        /// 分片数量。
        public let shardCount: Int

        /// 校验并保存配置。
        ///
        /// - Parameters:
        ///   - maximumEntries: 条目上限，需大于零。
        ///   - maximumBytes: 字节上限，需大于零。
        ///   - shardCount: 分片数量，需大于零且不超过条目与字节上限。
        ///
        /// 参数不满足上述关系时直接失败，避免出现无法容纳任何条目的分片。
        public init(maximumEntries: Int, maximumBytes: Int, shardCount: Int) {
            precondition(maximumEntries > 0)
            precondition(maximumBytes > 0)
            precondition(shardCount > 0)
            precondition(shardCount <= maximumEntries)
            precondition(shardCount <= maximumBytes)
            self.maximumEntries = maximumEntries
            self.maximumBytes = maximumBytes
            self.shardCount = shardCount
        }
    }

    // Only the request ID may differ. Synthesized equality compares every field of the
    // authorized envelope, including the contents of each event and unknown fields.
    private struct Key: Hashable, Sendable {
        let envelope: IMV2Envelope
        let compressed: Bool
        let byteLimit: Int
        let threshold: Int
        let expansionRatio: Int

        func hash(into hasher: inout Hasher) {
            let page = envelope.groupEventPage
            hasher.combine(page.roomID)
            hasher.combine(page.nextRoomSequence)
            hasher.combine(page.events.count)
            hasher.combine(page.events.first?.sourceEventID)
            hasher.combine(page.events.last?.sourceEventID)
            hasher.combine(compressed)
            hasher.combine(byteLimit)
            hasher.combine(threshold)
            hasher.combine(expansionRatio)
        }
    }

    private final class Node: @unchecked Sendable {
        let key: Key
        let frame: V2Frame
        let byteCost: Int
        var previous: Key?
        var next: Key?

        init(key: Key, frame: V2Frame, byteCost: Int, previous: Key?) {
            self.key = key
            self.frame = frame
            self.byteCost = byteCost
            self.previous = previous
        }
    }

    private struct State: Sendable {
        var nodes: [Key: Node] = [:]
        var leastRecentlyUsed: Key?
        var mostRecentlyUsed: Key?
        var bytes = 0
        var hits: UInt64 = 0
        var misses: UInt64 = 0
        var evictions: UInt64 = 0
    }

    private final class Shard: Sendable {
        let maximumEntries: Int
        let maximumBytes: Int
        let state = Mutex(State())

        init(maximumEntries: Int, maximumBytes: Int) {
            self.maximumEntries = maximumEntries
            self.maximumBytes = maximumBytes
        }
    }

    private let shards: [Shard]

    /// 以配置创建缓存。
    ///
    /// - Parameter configuration: 缓存容量配置。
    public init(configuration: Configuration) {
        shards = (0 ..< configuration.shardCount).map { index in
            Shard(
                maximumEntries: Self.partitionedLimit(
                    total: configuration.maximumEntries,
                    partitions: configuration.shardCount,
                    index: index
                ),
                maximumBytes: Self.partitionedLimit(
                    total: configuration.maximumBytes,
                    partitions: configuration.shardCount,
                    index: index
                )
            )
        }
    }

    /// 为非群分页信封返回 `nil`，使调用方保留普通编解码路径。
    ///
    /// 冷表示在分片内只有一个生产者；同一不可变分页的其他请求会等待这次短时有界编码，
    /// 随后直接命中缓存。
    ///
    /// - Parameters:
    ///   - envelope: 待编码信封。
    ///   - frameVersion: 协商的帧版本，必须为当前版本。
    ///   - compression: 协商的压缩方式。
    ///   - maximumUncompressedPayloadBytes: 未压缩载荷上限。
    ///   - compressionThresholdBytes: 启用压缩的阈值。
    ///   - maximumExpansionRatio: 解压膨胀比上限。
    /// - Returns: 已编码帧；非群分页信封返回 `nil`。
    /// - Throws: 编码失败或超出协商上限时抛出。
    func frame(
        for envelope: IMV2Envelope,
        frameVersion: UInt8,
        compression: V2NegotiatedFrameCompression?,
        maximumUncompressedPayloadBytes: Int,
        compressionThresholdBytes: Int,
        maximumExpansionRatio: Int
    ) throws -> V2Frame? {
        guard frameVersion == UInt8(IMV2ProtocolVersion.current),
              case .groupEventPage? = envelope.body else { return nil }
        var canonical = envelope
        canonical.requestID = 0
        let key = Key(envelope: canonical, compressed: compression == .zlib,
            byteLimit: maximumUncompressedPayloadBytes, threshold: compressionThresholdBytes, expansionRatio: maximumExpansionRatio)
        let shard = shards[Int(UInt(bitPattern: key.hashValue) % UInt(shards.count))]
        let frame = try shard.state.withLock { state in
            if let node = state.nodes[key] {
                state.hits &+= 1
                Self.touch(node.key, node: node, state: &state)
                return node.frame
            }
            state.misses &+= 1
            let (frame, rawSize) = try V2ServerProtobufFrameCodec.encodeGroupPageForCache(canonical,
                frameVersion: frameVersion, compression: compression, maximumUncompressedPayloadBytes: maximumUncompressedPayloadBytes,
                compressionThresholdBytes: compressionThresholdBytes, maximumExpansionRatio: maximumExpansionRatio)
            // Budget for both the retained page and its encoded representation.
            guard rawSize <= shard.maximumBytes - frame.payload.count else { return frame }
            let node = Node(key: key, frame: frame, byteCost: rawSize + frame.payload.count, previous: state.mostRecentlyUsed)
            if let tail = state.mostRecentlyUsed { state.nodes[tail]?.next = key }
            else { state.leastRecentlyUsed = key }
            state.nodes[key] = node
            state.mostRecentlyUsed = key
            state.bytes += node.byteCost
            Self.evictIfNeeded(maximumEntries: shard.maximumEntries, maximumBytes: shard.maximumBytes, state: &state)
            return frame
        }
        return .init(version: frame.version, flags: frame.flags, command: frame.command, requestID: envelope.requestID, payload: frame.payload)
    }

    /// 读取当前缓存快照。
    ///
    /// - Returns: 条目数、字节数与各项累计计数。
    public func snapshot() -> V2PreparedGroupEventPageCacheSnapshot {
        shards.reduce(into: V2PreparedGroupEventPageCacheSnapshot(entries: 0, bytes: 0, hits: 0, misses: 0, evictions: 0)) {
            aggregate, shard in
            let value = shard.state.withLock {
                V2PreparedGroupEventPageCacheSnapshot(
                    entries: $0.nodes.count,
                    bytes: $0.bytes,
                    hits: $0.hits,
                    misses: $0.misses,
                    evictions: $0.evictions
                )
            }
            aggregate = .init(
                entries: aggregate.entries + value.entries,
                bytes: aggregate.bytes + value.bytes,
                hits: aggregate.hits &+ value.hits,
                misses: aggregate.misses &+ value.misses,
                evictions: aggregate.evictions &+ value.evictions
            )
        }
    }

    private static func partitionedLimit(total: Int, partitions: Int, index: Int) -> Int {
        total / partitions + (index < total % partitions ? 1 : 0)
    }

    private static func touch(_ key: Key, node: Node, state: inout State) {
        guard state.mostRecentlyUsed != key else { return }
        unlink(key, node: node, state: &state)
        node.previous = state.mostRecentlyUsed
        node.next = nil
        if let tail = state.mostRecentlyUsed {
            state.nodes[tail]?.next = key
        } else {
            state.leastRecentlyUsed = key
        }
        state.mostRecentlyUsed = key
    }

    private static func unlink(_ key: Key, node: Node, state: inout State) {
        if let previous = node.previous {
            state.nodes[previous]?.next = node.next
        } else if state.leastRecentlyUsed == key {
            state.leastRecentlyUsed = node.next
        }
        if let next = node.next {
            state.nodes[next]?.previous = node.previous
        } else if state.mostRecentlyUsed == key {
            state.mostRecentlyUsed = node.previous
        }
    }

    private static func evictIfNeeded(
        maximumEntries: Int,
        maximumBytes: Int,
        state: inout State
    ) {
        while state.nodes.count > maximumEntries || state.bytes > maximumBytes {
            guard let key = state.leastRecentlyUsed,
                  let node = state.nodes.removeValue(forKey: key)
            else { return }
            unlink(key, node: node, state: &state)
            state.bytes -= node.byteCost
            state.evictions &+= 1
        }
    }
}
