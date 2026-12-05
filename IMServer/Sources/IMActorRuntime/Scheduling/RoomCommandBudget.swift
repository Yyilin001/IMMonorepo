import Foundation
import IMActorContracts
import IMCore
import Synchronization

/// 许可在排队、执行或等待对账期间持续占用容量。
/// 只有签发该许可的预算才能归还容量。
public struct RoomCommandPermit: Equatable, Sendable {
    public let roomID: RoomID
    public let byteCount: Int
    public let isReservation: Bool
    fileprivate let budgetID: UUID
    fileprivate let permitID: UUID
}



/// 房间和宿主准入不等待，避免过载产生另一条无界队列。
/// 激活实例持有每份许可，直至持久化结果完成。
public final class RoomCommandBudget: Sendable {
    private let identity = UUID()
    private let configuration: RoomRuntimeConfiguration
    // Only bounded accounting lives here. Decoding, I/O and awaiting room work
    // happen outside this synchronous critical section, without an actor hop.
    private let state = Mutex(State())

    private struct State: Sendable {
        var permits: [UUID: RoomCommandPermit] = [:]
        var rooms: [RoomID: RoomUsage] = [:]
        var totalBytes = 0
        var reservationCount = 0
        var peakCommandCount = 0
        var peakByteCount = 0
    }

    public init(configuration: RoomRuntimeConfiguration) {
        self.configuration = configuration
    }

    public func acquire<Request>(roomID: RoomID, request: Request) throws -> RoomCommandPermit {
        try acquire(roomID: roomID, byteCount: ActorPayloadBudget.retainedBytes(of: request), isReservation: false)
    }

    /// 预留屏障共用普通请求的数量与字节上限，
    /// 并有独立的宿主级并发上限；没有额外的无界等待队列。
    func acquireReservation(roomID: RoomID, byteCount: Int) throws -> RoomCommandPermit {
        try acquire(roomID: roomID, byteCount: byteCount, isReservation: true)
    }

    func acquire(roomID: RoomID, byteCount: Int, isReservation: Bool = false) throws -> RoomCommandPermit {
        guard byteCount > 0, byteCount <= configuration.maximumRequestBytes else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        let permit = RoomCommandPermit(
            roomID: roomID, byteCount: byteCount, isReservation: isReservation,
            budgetID: identity, permitID: UUID()
        )
        return try state.withLock { state in
            let usage = state.rooms[roomID] ?? RoomUsage()
            guard (!isReservation || state.reservationCount < configuration.maximumConcurrentReservations),
                  state.permits.count < configuration.maximumQueuedCommandsPerHost,
                  usage.commandCount < configuration.maximumQueuedCommandsPerRoom,
                  byteCount <= configuration.maximumQueuedBytesPerHost - state.totalBytes,
                  byteCount <= configuration.maximumQueuedBytesPerRoom - usage.byteCount
            else { throw RoomCallFailure.notAccepted(.overloaded) }

            state.permits[permit.permitID] = permit
            state.rooms[roomID] = RoomUsage(
                commandCount: usage.commandCount + 1, byteCount: usage.byteCount + byteCount
            )
            state.totalBytes += byteCount
            state.peakCommandCount = max(state.peakCommandCount, state.permits.count)
            state.peakByteCount = max(state.peakByteCount, state.totalBytes)
            if isReservation { state.reservationCount += 1 }
            return permit
        }
    }

    /// 取消和完成可以安全地竞速。迟到的重复通知或其他宿主预算的许可
    /// 不能再次扣减容量。
    @discardableResult
    public func release(_ permit: RoomCommandPermit) -> Bool {
        guard permit.budgetID == identity else { return false }
        return state.withLock { state in
            guard state.permits[permit.permitID] == permit,
                  let usage = state.rooms[permit.roomID] else { return false }
            state.permits.removeValue(forKey: permit.permitID)
            state.totalBytes -= permit.byteCount
            if permit.isReservation { state.reservationCount -= 1 }
            if usage.commandCount == 1 {
                state.rooms.removeValue(forKey: permit.roomID)
            } else {
                state.rooms[permit.roomID] = RoomUsage(
                    commandCount: usage.commandCount - 1,
                    byteCount: usage.byteCount - permit.byteCount
                )
            }
            return true
        }
    }

    public func snapshot() -> RoomCommandBudgetSnapshot {
        state.withLock { state in
            RoomCommandBudgetSnapshot(
                commandCount: state.permits.count, byteCount: state.totalBytes, roomCount: state.rooms.count,
                reservationCount: state.reservationCount,
                peakCommandCount: state.peakCommandCount, peakByteCount: state.peakByteCount
            )
        }
    }

    private struct RoomUsage: Sendable {
        var commandCount = 0
        var byteCount = 0
    }
}
