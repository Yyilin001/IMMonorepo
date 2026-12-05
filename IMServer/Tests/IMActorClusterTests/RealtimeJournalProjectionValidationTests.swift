import Foundation
import Testing
import IMActorContracts
import IMCore
@testable import IMActorCluster

@Suite("Journal projection transport receipt domains")
struct RealtimeJournalProjectionValidationTests {
    @Test func baselineRequiresActualInstalledCutWithoutPublisherGrant() throws {
        let source = RealtimeJournalSource(sourceID: "room", incarnationID: UUID(), partitionID: 0)
        let fence = RealtimeJournalProjectionFence(publisherIncarnationID: UUID(), sourceLeaseEpoch: 1,
            sourceLeaseToken: UUID(), sourceLeaseExpiresAt: Date(), routingPartitionEpoch: 1,
            routingLeaseToken: UUID(), sessionID: UUID(), interestGeneration: 1, gatewayIncarnationID: UUID())
        let batch = RealtimeJournalProjectionBatch(source: source, fence: fence, payload: .baseline(minimumCut: 7))
        try validateJournalProjectionBatch(batch, limits: .init())
        try validateJournalProjectionReceipt(.applied(.init(batchID: batch.batchID, source: source,
            fence: fence, appliedThrough: 9, snapshotInstalled: true)), batch: batch)
        try validateJournalProjectionReceipt(.snapshotRequired, batch: batch)
        for (cut, installed) in [(6, true), (7, false)] {
            #expect(throws: ActorAuthenticationError.wrongRecipient) {
                try validateJournalProjectionReceipt(.applied(.init(batchID: batch.batchID, source: source,
                    fence: fence, appliedThrough: Int64(cut), snapshotInstalled: installed)), batch: batch)
            }
        }
        #expect(throws: ActorAuthenticationError.invalidRequest) {
            try validateJournalProjectionBatch(.init(source: source, fence: fence, payload: .baseline(minimumCut: -1)), limits: .init())
        }
        #expect(throws: ActorAuthenticationError.wrongRecipient) {
            try validateJournalProjectionReceipt(.headsApplied(.init(batchID: batch.batchID, source: source, fence: fence)), batch: batch)
        }
    }

    @Test func userControlHintCarriesVersionAndDeviceOnly() throws {
        let source = RealtimeJournalSource(sourceID: "user", incarnationID: UUID(), partitionID: 0)
        let fence = RealtimeJournalProjectionFence(publisherIncarnationID: UUID(), sourceLeaseEpoch: 1,
            sourceLeaseToken: UUID(), sourceLeaseExpiresAt: Date(), routingPartitionEpoch: 1,
            routingLeaseToken: UUID(), sessionID: UUID(), interestGeneration: 1, gatewayIncarnationID: UUID())
        let user = UserID(uuid: UUID()), device = UUID()
        let entry = RealtimeJournalProjectionEntry(sequence: 1,
            change: .userControlInvalidation(userID: user, controlVersion: 1, deviceID: device))
        try validateJournalProjectionBatch(.init(source: source, fence: fence,
            payload: .changes(fromExclusive: 0, throughInclusive: 1, entries: [entry])), limits: .init())
        let membership = RealtimeJournalProjectionEntry(sequence: 1,
            change: .userControlInvalidation(userID: user, controlVersion: 2, deviceID: nil,
                membershipRoomID: RoomID(uuid: UUID())))
        try validateJournalProjectionBatch(.init(source: source, fence: fence,
            payload: .changes(fromExclusive: 0, throughInclusive: 1, entries: [membership])), limits: .init())
        let encoded = try ActorProtobuf.encode(membership)
        #expect(try ActorProtobuf.decode(RealtimeJournalProjectionEntry.self, from: encoded) == membership)
        let malformedRoom = RealtimeJournalProjectionEntry(sequence: 1,
            change: .userControlInvalidation(userID: user, controlVersion: 2, deviceID: nil,
                membershipRoomID: try RoomID("invalid")))
        #expect(throws: ActorAuthenticationError.invalidRequest) {
            try validateJournalProjectionBatch(.init(source: source, fence: fence,
                payload: .changes(fromExclusive: 0, throughInclusive: 1, entries: [malformedRoom])), limits: .init())
        }
        let invalid = RealtimeJournalProjectionEntry(sequence: 1,
            change: .userControlInvalidation(userID: user, controlVersion: 0, deviceID: device))
        #expect(throws: ActorAuthenticationError.invalidRequest) {
            try validateJournalProjectionBatch(.init(source: source, fence: fence,
                payload: .changes(fromExclusive: 0, throughInclusive: 1, entries: [invalid])), limits: .init())
        }
    }

    @Test func headsCarryNoControlCheckpoint() throws {
        let source = RealtimeJournalSource(sourceID: "room", incarnationID: UUID(), partitionID: 0)
        let fence = RealtimeJournalProjectionFence(publisherIncarnationID: UUID(), sourceLeaseEpoch: 1,
            sourceLeaseToken: UUID(), sourceLeaseExpiresAt: Date(), routingPartitionEpoch: 1,
            routingLeaseToken: UUID(), sessionID: UUID(), interestGeneration: 1, gatewayIncarnationID: UUID())
        let batch = RealtimeJournalProjectionBatch(source: source, fence: fence,
            payload: .heads([.init(roomID: RoomID(uuid: UUID()), highWatermark: 90, ownerEpoch: 0, controlVersion: 0)]))
        try validateJournalProjectionBatch(batch, limits: .init())
        try validateJournalProjectionReceipt(.headsApplied(.init(batchID: batch.batchID, source: source, fence: fence)), batch: batch)
        #expect(throws: ActorAuthenticationError.wrongRecipient) {
            try validateJournalProjectionReceipt(.applied(.init(batchID: batch.batchID, source: source, fence: fence,
                appliedThrough: 90, snapshotInstalled: false)), batch: batch)
        }
        let control = RealtimeJournalProjectionBatch(source: source, fence: fence,
            payload: .changes(fromExclusive: 0, throughInclusive: 3, entries: []))
        #expect(throws: ActorAuthenticationError.wrongRecipient) {
            try validateJournalProjectionReceipt(.applied(.init(batchID: control.batchID, source: source, fence: fence,
                appliedThrough: 90, snapshotInstalled: false)), batch: control)
        }
    }
}
