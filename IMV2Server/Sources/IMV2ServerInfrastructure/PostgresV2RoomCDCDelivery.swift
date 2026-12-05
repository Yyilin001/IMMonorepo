import FluentKit
import Foundation
import IMV2Core
import IMV2ServerContracts
import SQLKit

/// Handles facts in source commit order. A slow group's durable room watermark
/// lets other rooms continue while that group's audience is drained by page.
package struct PostgresV2RoomCDCDelivery: Sendable {
    private let database: any Database
    private let progress: PostgresV2RoomDispatchProgressStore
    private let projector: PostgresV2UserStateEventProjector
    private static let inlineRecipients = 32
    private static let recipientPage = 128
    private static let roomsPerPageBatch = 8
    static let maximumFactsPerTransaction = 512

    let concurrentWriters: Int

    package init(database: any Database, concurrentWriters: Int = 1) throws {
        self.concurrentWriters = max(1, min(8, concurrentWriters))
        self.database = database
        progress = .init(database: database)
        projector = try .init(database: database)
    }

    package func persist(_ facts: [V2RoomDispatchFact]) async throws {
        let lanes = Self.independentDirectBatches(facts, limit: concurrentWriters)
        guard lanes.count > 1 else { return try await persistSerial(facts) }
        // The replication loop waits for every transaction before confirming the LSN.
        // A failed lane leaves the entire window replayable via the durable room cursors.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for lane in lanes { group.addTask { try await self.persistSerial(lane) } }
            try await group.waitForAll()
        }
    }

    /// Group by the transitive closure of shared rooms and both direct participants.
    /// Unknown/group audiences are barriers. Each component keeps WAL order.
    static func independentDirectBatches(_ facts: [V2RoomDispatchFact], limit: Int) -> [[V2RoomDispatchFact]] {
        guard limit > 1, facts.count >= 32 else { return [facts] }
        var parents = Array(facts.indices)
        var size = Array(repeating: 1, count: facts.count)
        func root(_ i: Int) -> Int {
            var j = i
            while parents[j] != j {
                parents[j] = parents[parents[j]]
                j = parents[j]
            }
            return j
        }
        func join(_ i: Int, _ j: Int?) {
            guard let j else { return }
            var a = root(i), b = root(j)
            guard a != b else { return }
            if size[a] < size[b] { swap(&a, &b) }
            parents[b] = a
            size[a] += size[b]
        }
        var rooms: [RoomID: Int] = [:], users: [UserID: Int] = [:]
        for (i, fact) in facts.enumerated() {
            guard fact.messageID != nil, fact.groupCapacityClass == nil,
                  let sender = fact.senderID, let recipient = fact.directRecipientID else { return [facts] }
            join(i, rooms.updateValue(i, forKey: fact.roomID))
            join(i, users.updateValue(i, forKey: sender))
            join(i, users.updateValue(i, forKey: recipient))
        }
        let count = min(limit, (facts.count + 31) / 32)
        var lanes = Array(repeating: [V2RoomDispatchFact](), count: count)
        var weights = Array(repeating: 0, count: count)
        var assignments: [Int: Int] = [:]
        for i in facts.indices {
            let component = root(i)
            let lane: Int
            if let assigned = assignments[component] { lane = assigned }
            else {
                lane = weights.indices.min { weights[$0] < weights[$1] } ?? 0
                assignments[component] = lane
                weights[lane] += size[component]
            }
            lanes[lane].append(facts[i])
        }
        return lanes.filter { !$0.isEmpty }
    }

    private func persistSerial(_ facts: [V2RoomDispatchFact]) async throws {
        var start = 0
        while start < facts.count {
            try Task.checkCancellation()
            let end = min(start + Self.maximumFactsPerTransaction, facts.count)
            let batch = facts[start..<end]
            try await v2WithRoomActivationTransaction(database: database, deadline: .now + .seconds(10)) { db in
                guard let sql = db as? any SQLDatabase else { throw V2RoomDispatchError.corruptPersistence }
                try await deliverSmallRoomsAndScheduleGroups(batch, in: sql)
            }
            start = end
        }
    }

    private func deliverSmallRoomsAndScheduleGroups(_ batch: ArraySlice<V2RoomDispatchFact>,
                                                    in sql: any SQLDatabase) async throws {
        let audiences = try await progress.audiences(for: Array(batch), pageSize: Self.inlineRecipients, in: sql)
        var changes: [UUID: V2RoomDispatchAdvance] = [:]
        var targets: [UserID: [V2RoomDispatchFact]] = [:]
        var projected = 0
        for (fact, audience) in zip(batch, audiences) {
            guard let room = fact.roomID.uuidValue else { throw V2RoomDispatchError.corruptPersistence }
            let prior = changes[room] ?? .init(delivered: audience.delivered, pending: audience.pending)
            guard fact.position > prior.pending else { continue }
            let recipients = audience.recipients.count
            let deferred = fact.canCoalesce || prior.pending > prior.delivered || recipients > Self.inlineRecipients
                || projected + recipients > PostgresV2UserStateEventProjector.maximumRoomFactProjections
            changes[room] = .init(delivered: deferred ? prior.delivered : fact.position, pending: fact.position)
            if !deferred {
                projected += recipients
                for user in audience.recipients { targets[user, default: []].append(fact) }
            }
        }
        let batchTargets = targets.map { V2RoomDispatchFactTarget(userID: $0.key, facts: $0.value) }
        if !batchTargets.isEmpty { try await projector.appendRoomFacts(batchTargets, in: sql) }
        try await progress.advance(changes, in: sql)
    }

    /// Call from a single background loop, rotating the supplied room cursor so
    /// a busy or failing group cannot starve other groups.
    package func drainPendingPages(after room: UUID?) async throws -> (lastRoom: UUID?, completed: Int, failed: Int) {
        let pages = try await progress.pendingPages(after: room, limit: Self.roomsPerPageBatch, pageSize: Self.recipientPage)
        let lastRoom = pages.last?.fact.roomID.uuidValue
        guard !pages.isEmpty else { return (lastRoom, 0, 0) }
        var targets: [UserID: [V2RoomDispatchFact]] = [:]
        for page in pages {
            for user in page.recipients { targets[user, default: []].append(page.fact) }
        }
        let batchTargets = targets.map { V2RoomDispatchFactTarget(userID: $0.key, facts: $0.value) }
        do {
            try await v2WithRoomActivationTransaction(database: database, deadline: .now + .seconds(10)) { db in
                guard let sql = db as? any SQLDatabase else { throw V2RoomDispatchError.corruptPersistence }
                if !batchTargets.isEmpty { try await projector.appendRoomFacts(batchTargets, in: sql) }
                for page in pages {
                    try Task.checkCancellation()
                    guard try await progress.complete(page, in: sql) else { throw V2RoomDispatchError.corruptPersistence }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (lastRoom, 0, pages.count)
        }
        return (pages.count < Self.roomsPerPageBatch ? nil : lastRoom, pages.count, 0)
    }

    package func discoverLargeRooms(after room: UUID?) async throws -> (lastRoom: UUID?, scheduled: Int) {
        try await progress.discoverLargeRooms(after: room)
    }
}
