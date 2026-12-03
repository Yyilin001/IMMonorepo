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

    package init(database: any Database) throws {
        self.database = database
        progress = .init(database: database)
        projector = try .init(database: database)
    }

    package func persist(_ facts: [V2RoomDispatchFact]) async throws {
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
