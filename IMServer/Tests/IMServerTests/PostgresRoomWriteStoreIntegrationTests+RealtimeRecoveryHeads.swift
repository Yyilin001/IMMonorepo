import Foundation
import IMActorContracts
import IMCore
@testable import IMServerContracts
@testable import IMServerInfrastructure
import SQLKit
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("one recovery-head snapshot isolates missing and changed room authority")
    func realtimeRecoveryHeadsIsolateUnavailableTopics() async throws {
        try await withSeededRoom { database, _ in
            // This fixture's real shard-admission lease is valid from the
            // seeded business instant to +100 seconds. Room creation must
            // use that original fixture clock; recovery-head reads themselves
            // have no lease-time dependency.
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let opened = try await DirectRoomOperationTestFixture(database: database,
                capacityProfile: forwardImportTestProfile(), roomShardID: "room-a",
                roomID: .init(uuid: UUID()), now: { now }).openedIdentity(
                    actorUserID: senderID, operationID: .init(uuid: UUID()),
                    targetUserID: .init(uuid: memberTwoUUID),
                    firstSubmissionDeadlineMilliseconds: UInt64(now.timeIntervalSince1970 * 1_000) + 60_000)
            let owner = try RoomDataOwner(shardID: "room-a", epoch: 0)
            let valid = RealtimeTopic(kind: .roomEvents, id: opened.roomID.rawValue, owner: owner)
            let changed = try RealtimeTopic(kind: .roomEvents, id: opened.roomID.rawValue,
                owner: .init(shardID: "room-a", epoch: 1))
            let wrongShard = try RealtimeTopic(kind: .roomEvents, id: opened.roomID.rawValue,
                owner: .init(shardID: "room-b", epoch: 0))
            let missing = RealtimeTopic(kind: .roomEvents, id: UUID().uuidString.lowercased(), owner: owner)
            let invalid = RealtimeTopic(kind: .roomEvents, id: "invalid-room", owner: owner)
            let topics = [valid, changed, wrongShard, missing, invalid]
            let reader = try PostgresRealtimeRoomHeadReader(database: database)
            let values = try await reader.heads(topics: topics)
            #expect(Set(values.keys) == Set(topics))
            #expect(values[changed] == .unavailable(.wrongOwner))
            #expect(values[wrongShard] == .unavailable(.wrongOwner))
            #expect(values[missing] == .unavailable(.wrongOwner))
            #expect(values[invalid] == .unavailable(.invalid))
            guard case .available(let actualHead) = values[valid] else {
                Issue.record("healthy authority lost to an unavailable sibling"); return
            }
            // A second healthy snapshot preserves the same actual room head;
            // unavailable siblings neither mutate it nor fabricate zero rows.
            #expect(try await reader.heads(topics: [valid])[valid] == .available(actualHead))
        }
    }
}
