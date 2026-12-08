import IMServerContracts
import Foundation
import IMCore

// 拉取有意与用户同步 ACK 独立。混合房间保留持久化本地房间游标；
// 标准房间只将其作为前台预览，仍由用户同步负责确认。
// 投影按源事件 ID 建键，因此重试具备幂等性。
/// 房间事件日志服务。
///
/// 拉取刻意独立于用户同步确认：混合大群使用持久化的房间游标，
/// 标准房间只把它当作前台预览，确认权威仍是用户同步。重试是幂等的，
/// 因为投影以来源事件标识为准。
public struct GroupEventLogService: Sendable {
    /// 单页允许的最大事件数。
    public static let maximumPageSize = 500

    private let store: any GroupEventLogStore

    public init(store: any GroupEventLogStore) { self.store = store }

    /// 拉取一页房间事件。
    ///
    /// 会校验起始序号与分页大小，并复核返回分页的单调性与边界。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间。
    ///   - actorUserID: 发起拉取的用户。
    ///   - afterRoomSequence: 起始序号。
    ///   - pageSize: 本页最多返回的事件数，需落在 `1...maximumPageSize`。
    /// - Returns: 已校验的事件分页。
    /// - Throws: 参数越界时抛出 ``GroupEventLogError/invalidRequest``；
    ///   分页序号不单调或越界时抛出 ``GroupEventLogError/corruptPersistenceState``；
    ///   其余错误来自存储实现。
    public func pull(roomID: RoomID, actorUserID: UserID, afterRoomSequence: UInt64, pageSize: Int) async throws -> GroupEventLogPage {
        guard (try? RoomCursor(afterRoomSequence)) != nil,
              pageSize > 0,
              pageSize <= Self.maximumPageSize
        else { throw GroupEventLogError.invalidRequest }
        let page = try await store.pull(roomID: roomID, actorUserID: actorUserID,
            afterRoomSequence: afterRoomSequence, pageSize: pageSize)
        guard page.roomID == roomID, page.events.count <= pageSize,
              page.nextRoomSequence <= UInt64(Int64.max), page.nextRoomSequence >= afterRoomSequence,
              !page.hasMore || page.nextRoomSequence > afterRoomSequence
        else { throw GroupEventLogError.corruptPersistenceState }
        var previous = afterRoomSequence
        for event in page.events {
            guard event.roomSequence > previous, event.roomSequence <= page.nextRoomSequence else {
                throw GroupEventLogError.corruptPersistenceState
            }
            previous = event.roomSequence
        }
        return page
    }

    /// 倒序尾部拉取一页房间事件（支持进房 1 RTT 首屏直达与按需向前补洞）。
    public func pullTail(
        roomID: RoomID,
        actorUserID: UserID,
        beforeRoomSequence: UInt64,
        pageSize: Int
    ) async throws -> GroupEventTailLogPage {
        guard (try? RoomCursor(beforeRoomSequence)) != nil,
              pageSize > 0,
              pageSize <= Self.maximumPageSize
        else { throw GroupEventLogError.invalidRequest }
        let page = try await store.pullTail(
            roomID: roomID,
            actorUserID: actorUserID,
            beforeRoomSequence: beforeRoomSequence,
            pageSize: pageSize
        )
        guard page.roomID == roomID,
              page.events.count <= pageSize,
              page.headRoomSequence <= UInt64(Int64.max),
              page.oldestReturnedSequence <= UInt64(Int64.max),
              page.newestReturnedSequence <= UInt64(Int64.max)
        else { throw GroupEventLogError.corruptPersistenceState }
        var previous: UInt64 = 0
        for event in page.events {
            guard event.roomSequence > previous,
                  beforeRoomSequence == 0 || event.roomSequence < beforeRoomSequence
            else { throw GroupEventLogError.corruptPersistenceState }
            previous = event.roomSequence
        }
        return page
    }

    /// 校验前台连接是否可以订阅。
    ///
    /// 该检查在网关保留任何进程内观察者状态之前完成。调用方在拿到结果后仍需按游标拉取，
    /// 因为房间可能紧接着就推进了水位。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间。
    ///   - actorUserID: 发起订阅的用户。
    /// - Returns: 已校验的订阅结果。
    /// - Throws: 水位或成员修订超出可编码范围时抛出
    ///   ``GroupEventLogError/corruptPersistenceState``；其余错误来自存储实现。
    public func subscribe(roomID: RoomID, actorUserID: UserID) async throws -> GroupEventSubscription {
        let subscription = try await store.subscribe(roomID: roomID, actorUserID: actorUserID)
        guard subscription.highWatermark <= UInt64(Int64.max),
              subscription.membershipRevision <= UInt64(Int64.max)
        else { throw GroupEventLogError.corruptPersistenceState }
        return subscription
    }
}
