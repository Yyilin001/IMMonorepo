@testable import IMServerApplication
@testable import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure

/// Runs the current control manifest and fixed owner bootstrap against actual
/// stores; no legacy creation coordinator or draft table is reproduced.
struct GroupCreationOperationTestFixture: Sendable {
    let store: PostgresGroupCreationOperationStore

    init(control: any Database, owner: any Database, shardID: String,
         capacityProfile: CapacityProfile, now: @escaping @Sendable () -> Date) throws {
        let executor = try RoomBootstrapDomainExecutor(shardID: shardID,
            direct: PostgresDirectMessagingStore(database: owner, identityReader: PostgresDirectRoomIdentityReader(database: control), projectionDelivery: SuccessfulProjectionDelivery()), group: PostgresGroupMessagingStore(database: owner),
            capacityProfile: capacityProfile, now: now)
        let bootstrap = ActorCreationBootstrapPort(execute: { command, _ in
            try await executor.execute(command)
        }, stage: { placement, page, _ in
            try await executor.stage(intent: placement, page: page)
        })
        store = try PostgresGroupCreationOperationStore(database: control,
            roomShardID: shardID, bootstrap: bootstrap, capacityProfile: capacityProfile)
    }

    struct CreatedIdentity: Sendable {
        let receipt: GroupCreationReceipt
        let roomID: RoomID
        let title: String
        let capacityClass: GroupCapacityClass
        let memberCount: Int
    }

    func create(intent: GroupCreationIntent, canonicalMembers: [UserID], now: Date) async throws -> CreatedIdentity {
        guard intent.audienceDigest == (try GroupCreationAudience.digest(canonicalMembers)) else {
            throw GroupCreationValidationError.invalidIntent
        }
        _ = try await store.begin(intent, now: now)
        let size = GroupCreationAudience.maximumPageMembers
        for offset in stride(from: 0, to: canonicalMembers.count, by: size) {
            _ = try await store.append(.init(intent: intent, offset: offset,
                memberUserIDs: Array(canonicalMembers[offset..<min(offset+size,canonicalMembers.count)])), now: now)
        }
        var result = try await store.finalize(intent, now: now, deadline: ContinuousClock.now.advanced(by: .seconds(30)))
        // Each advancement copies at most one owner manifest page.
        for _ in 0...(canonicalMembers.count/size+2) {
            if case .receipt(let receipt) = result, case .created(let room,let title,let capacity,let count) = receipt.outcome {
                guard receipt.validates(intent: intent) else { throw GroupCreationValidationError.invalidReceipt }
                return .init(receipt: receipt, roomID: room, title: title, capacityClass: capacity, memberCount: count)
            }
            result = try await store.recover(.init(intent: intent, action: .query), now: now)
        }
        throw GroupMessagingStoreError.corruptPersistenceState
    }
}
