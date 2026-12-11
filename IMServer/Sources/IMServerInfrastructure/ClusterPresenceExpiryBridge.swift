import Foundation
import IMCore
import Synchronization

/// 集群在线状态节点注册句柄；释放节点或停机时调用 `unregister()` 移除对应节点条目。
public final class ClusterPresenceNodeRegistration: Sendable {
    private let onUnregister: @Sendable () -> Void
    private let unregistered = Mutex(false)

    init(onUnregister: @escaping @Sendable () -> Void) {
        self.onUnregister = onUnregister
    }

    public func unregister() {
        let shouldRun = unregistered.withLock { already in
            if already { return false }
            already = true
            return true
        }
        if shouldRun {
            onUnregister()
        }
    }
}

/// 进程内共享、且可扩展接入远端 RPC 节点的跨网关在线租约注册表。
///
/// - 同进程多网关（含集群集成测试与多实例合署场景）：通过 `registerLocalStore(nodeID:store:)`
///   直接暴露本节点的 64 分片 `InMemoryLivePresenceStore`，零网络开销。
/// - 跨进程多网关集群：可通过 `registerRemotePeer(nodeID:provider:)` 注册任意实现
///   `CrossGatewayPresenceExpiryQuerying` 的远端查询适配器，无需修改现有二进制线协议。
public final class ClusterPresencePeerRegistry: Sendable {
    public static let shared = ClusterPresencePeerRegistry()

    enum Entry: Sendable {
        case localStore(InMemoryLivePresenceStore)
        case remoteProvider(any CrossGatewayPresenceExpiryQuerying)
    }

    private struct Record: Sendable {
        let token: UUID
        let entry: Entry
    }

    private let records = Mutex<[String: Record]>([:])

    public init() {}

    @discardableResult
    public func registerLocalStore(
        nodeID: String,
        store: InMemoryLivePresenceStore
    ) -> ClusterPresenceNodeRegistration {
        register(nodeID: nodeID, entry: .localStore(store))
    }

    @discardableResult
    public func registerRemotePeer(
        nodeID: String,
        provider: any CrossGatewayPresenceExpiryQuerying
    ) -> ClusterPresenceNodeRegistration {
        register(nodeID: nodeID, entry: .remoteProvider(provider))
    }

    private func register(nodeID: String, entry: Entry) -> ClusterPresenceNodeRegistration {
        let token = UUID()
        records.withLock { map in
            map[nodeID] = Record(token: token, entry: entry)
        }
        return ClusterPresenceNodeRegistration { [weak self] in
            self?.unregister(nodeID: nodeID, token: token)
        }
    }

    private func unregister(nodeID: String, token: UUID) {
        records.withLock { map in
            if map[nodeID]?.token == token {
                map.removeValue(forKey: nodeID)
            }
        }
    }

    func peerEntries(excluding localNodeID: String) -> [Entry] {
        records.withLock { map in
            map.compactMap { nodeID, record in
                nodeID == localNodeID ? nil : record.entry
            }
        }
    }
}

/// 基于 `ClusterPresencePeerRegistry` 的 `CrossGatewayPresenceExpiryQuerying` 实现。
///
/// 查询时会跳过 `localNodeID` 本身，只聚合其他网关节点上的未过期在线租约，
/// 供 `PostgresLiveActivityStore` 合并跨网关在线状态，以及供 `DeviceConnectionRegistry`
/// 在本地连接断开后阻止误离线广播。
public struct ClusterPresenceExpiryBridge: CrossGatewayPresenceExpiryQuerying, Sendable {
    public let localNodeID: String
    private let registry: ClusterPresencePeerRegistry

    public init(
        localNodeID: String,
        registry: ClusterPresencePeerRegistry = .shared
    ) {
        self.localNodeID = localNodeID
        self.registry = registry
    }

    public func latestVisibleExpiry(for userID: UserID, now: Date) async throws -> Date? {
        let peers = registry.peerEntries(excluding: localNodeID)
        guard !peers.isEmpty else { return nil }
        var latest: Date?
        for peer in peers {
            let candidate: Date?
            switch peer {
            case .localStore(let store):
                candidate = store.latestVisibleExpiry(for: userID, now: now)
            case .remoteProvider(let provider):
                candidate = try await provider.latestVisibleExpiry(for: userID, now: now)
            }
            if let candidate, candidate > now {
                latest = latest.map { max($0, candidate) } ?? candidate
            }
        }
        return latest
    }

    public func latestVisibleExpiries(for userIDs: [UserID], now: Date) async throws -> [UserID: Date] {
        guard !userIDs.isEmpty else { return [:] }
        let peers = registry.peerEntries(excluding: localNodeID)
        guard !peers.isEmpty else { return [:] }
        var merged: [UserID: Date] = [:]
        merged.reserveCapacity(userIDs.count)
        for peer in peers {
            switch peer {
            case .localStore(let store):
                for userID in userIDs {
                    if let candidate = store.latestVisibleExpiry(for: userID, now: now), candidate > now {
                        merged[userID] = merged[userID].map { max($0, candidate) } ?? candidate
                    }
                }
            case .remoteProvider(let provider):
                let remote = try await provider.latestVisibleExpiries(for: userIDs, now: now)
                for (userID, candidate) in remote where candidate > now {
                    merged[userID] = merged[userID].map { max($0, candidate) } ?? candidate
                }
            }
        }
        return merged
    }
}
