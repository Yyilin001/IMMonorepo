import Foundation
import IMV2ActorContracts
import IMV2Core

/// Both dimensions are monotonic on the wire. Queue occupancy is tracked separately.
public struct V2RoomSendCost: Sendable, Codable, Equatable {
    let requests: UInt64
    let bytes: UInt64
    static let zero = Self(requests: 0, bytes: 0)

    func covers(_ cost: Self) -> Bool { requests >= cost.requests && bytes >= cost.bytes }

    func adding(_ cost: Self) throws -> Self {
        let (count, countOverflow) = requests.addingReportingOverflow(cost.requests)
        let (size, sizeOverflow) = bytes.addingReportingOverflow(cost.bytes)
        guard !countOverflow, !sizeOverflow else { throw V2RoomSendWindowError.exhaustedEpoch }
        return .init(requests: count, bytes: size)
    }

    func subtracting(_ cost: Self) throws -> Self {
        guard covers(cost) else { throw V2RoomSendWindowError.insufficientCapacity }
        return .init(requests: requests - cost.requests, bytes: bytes - cost.bytes)
    }
}

enum V2RoomSendWindowError: Error, Equatable {
    case insufficientCapacity, staleSession, invalidCost, invalidCounter, exhaustedEpoch
    case repeatedBatch, sequenceOutsideWindow
}

/// Each instance belongs to a single authenticated session. Only a new grant can
/// increase sendable capacity. A business reply or an RPC timeout cannot do so.
struct V2GatewayCoreSendWindow: Sendable {
    let sessionID: UUID
    private(set) var granted = V2RoomSendCost.zero
    private(set) var spent = V2RoomSendCost.zero
    private(set) var returned = V2RoomSendCost.zero
    private(set) var nextBatch: UInt64 = 1

    var available: V2RoomSendCost { get throws { try granted.subtracting(spent).subtracting(returned) } }

    mutating func observeGrant(sessionID: UUID, cumulative: V2RoomSendCost) throws {
        guard sessionID == self.sessionID else { throw V2RoomSendWindowError.staleSession }
        if granted.covers(cumulative) { return }
        guard cumulative.covers(granted) else { throw V2RoomSendWindowError.invalidCounter }
        granted = cumulative
    }

    /// Claim immediately before dispatch. After this point an ambiguous write
    /// requires fencing the session. The caller cannot refund this batch.
    mutating func spend(_ cost: V2RoomSendCost) throws -> UInt64 {
        guard cost.requests > 0, cost.bytes >= cost.requests else { throw V2RoomSendWindowError.invalidCost }
        guard try available.covers(cost) else { throw V2RoomSendWindowError.insufficientCapacity }
        guard nextBatch < UInt64.max else { throw V2RoomSendWindowError.exhaustedEpoch }
        spent = try spent.adding(cost)
        defer { nextBatch += 1 }
        return nextBatch
    }

    mutating func returnIdle(_ cost: V2RoomSendCost) throws -> V2RoomSendCost {
        guard try available.covers(cost) else { throw V2RoomSendWindowError.insufficientCapacity }
        returned = try returned.adding(cost)
        return returned
    }
}

/// Core-side, owned by the session's serial executor. The allocator debits new
/// grants first, and receives only the deltas returned by finish, returnIdle or fence.
struct V2RoomCoreSessionWindow: Sendable {
    let sessionID: UUID
    private let maximumGap: UInt64
    private(set) var granted = V2RoomSendCost.zero
    private(set) var unclaimed = V2RoomSendCost.zero
    private var returned = V2RoomSendCost.zero
    private var sealed = false
    private var contiguous: UInt64 = 0
    private var later: Set<UInt64> = []
    // Retained only while actual work is live. Replay history is independent.
    private struct Batch: Sendable {
        var costs: [UInt64]
        var remaining: Int
    }
    private var active: [UInt64: Batch] = [:]
    var drained: Bool { sealed && active.isEmpty }

    init(sessionID: UUID, maximumGap: UInt64) {
        precondition(maximumGap > 0)
        self.sessionID = sessionID
        self.maximumGap = maximumGap
    }

    mutating func grant(_ cost: V2RoomSendCost) throws -> V2RoomSendCost {
        guard !sealed else { throw V2RoomSendWindowError.staleSession }
        let total = try granted.adding(cost)
        unclaimed = try unclaimed.adding(cost)
        granted = total
        return total
    }

    /// Costs are measured by the receiver from validated commands. A batch has
    /// its own sequence space so unrelated RPC traffic cannot open replay holes.
    mutating func accept(sessionID: UUID, batch: UInt64, measuredBytes: [UInt64],
                         claimed: V2RoomSendCost) throws {
        guard !sealed, sessionID == self.sessionID else { throw V2RoomSendWindowError.staleSession }
        guard batch > contiguous, !later.contains(batch) else { throw V2RoomSendWindowError.repeatedBatch }
        guard batch < .max, batch - contiguous <= maximumGap else {
            throw V2RoomSendWindowError.sequenceOutsideWindow
        }
        guard !measuredBytes.isEmpty, measuredBytes.count <= V2RoomMessageBatchItem.maximumCount else {
            throw V2RoomSendWindowError.invalidCost
        }
        var total = V2RoomSendCost.zero
        for bytes in measuredBytes {
            guard bytes > 0 else { throw V2RoomSendWindowError.invalidCost }
            total = try total.adding(.init(requests: 1, bytes: bytes))
        }
        guard claimed == total else { throw V2RoomSendWindowError.invalidCost }
        unclaimed = try unclaimed.subtracting(total)
        active[batch] = .init(costs: measuredBytes, remaining: measuredBytes.count)
        if batch == contiguous + 1 {
            contiguous = batch
            while later.remove(contiguous + 1) != nil { contiguous += 1 }
        } else {
            later.insert(batch)
        }
    }

    /// Late/duplicate completion releases nothing. Fencing does not cancel work
    /// or make a still-owned SQL/response slot available to another session.
    mutating func finish(batch: UInt64, item: Int) -> V2RoomSendCost {
        guard let count = active[batch]?.costs.count, item >= 0, item < count,
              let cost = active[batch]?.costs[item], cost > 0 else { return .zero }
        active[batch]!.costs[item] = 0
        active[batch]!.remaining -= 1
        if active[batch]!.remaining == 0 { active.removeValue(forKey: batch) }
        return .init(requests: 1, bytes: cost)
    }

    mutating func returnIdle(sessionID: UUID, cumulative: V2RoomSendCost) throws -> V2RoomSendCost {
        guard !sealed, sessionID == self.sessionID else { throw V2RoomSendWindowError.staleSession }
        if returned.covers(cumulative) { return .zero }
        guard cumulative.covers(returned) else { throw V2RoomSendWindowError.invalidCounter }
        let delta = try cumulative.subtracting(returned)
        unclaimed = try unclaimed.subtracting(delta)
        returned = cumulative
        return delta
    }

    mutating func fence() -> V2RoomSendCost {
        sealed = true
        later.removeAll(keepingCapacity: false)
        defer { unclaimed = .zero }
        return unclaimed
    }
}

public struct V2RoomSendClaim: Sendable, Codable, Equatable {
    let batch: UInt64
    let cost: V2RoomSendCost
}

extension V2ActorRPCRequest {
    var isSendWindowControl: Bool { if case .sendWindow = self { true } else { false } }

    /// Wire v4 uses fixed accounting weights, independent of the local ABI.
    /// Validated commands already bound each collection and string on ingress.
    var measuredSendBytes: [UInt64]? {
        switch self {
        case .roomCommand(.messaging(.sendOperation(let operation))):
            [Self.charge(operation)]
        case .messageBatch(let items):
            items.map { Self.charge($0.operation) }
        case .roomCommand(.messaging(.recoverSendOperation(let recovery))) where recovery.action == .closeIfAbsent:
            [UInt64(192 + recovery.identity.storageKey.utf8.count)]
        default: nil
        }
    }

    private static func charge(_ operation: V2MessageSendOperationCommand) -> UInt64 {
        let cmd = operation.command
        var size = UInt64(192 + cmd.roomID.rawValue.utf8.count + cmd.senderUserID.rawValue.utf8.count
                          + cmd.clientMessageID.rawValue.utf8.count + cmd.text.utf8.count)
        for item in cmd.media { size += UInt64(32 + item.mediaID.rawValue.utf8.count) }
        for item in cmd.mentions {
            size += 16
            if case .user(let user) = item { size += UInt64(user.rawValue.utf8.count) }
        }
        for item in cmd.entities { size += UInt64(32 + (item.linkURL?.absoluteString.utf8.count ?? 0)) }
        if let reply = cmd.replyTo { size += UInt64(16 + reply.messageID.rawValue.utf8.count) }
        return size
    }
}
