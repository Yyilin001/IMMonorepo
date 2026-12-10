import Foundation
import IMCore
import IMRealtimeProtocol
import Testing

@Suite("Ephemeral author delta recipient and binary payload contracts")
struct AuthorPresentationDeltaTests {
    @Test("round trip preserves stream ordering and recipient-specific room proof")
    func roundTrip() throws {
        let value = try fixture()
        #expect(try AuthorPresentationDelta.decode(value.encoded()) == value)

        let protoWire = try AuthorPresentationWireCodec.encode(delta: value)
        #expect(try AuthorPresentationWireCodec.decode(delta: protoWire) == value)

        var badActorWire = protoWire
        badActorWire.actorUserID = UUID().wireBytes
        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            _ = try AuthorPresentationWireCodec.decode(delta: badActorWire)
        }

        var badDeviceWire = protoWire
        badDeviceWire.deviceID = UUID().wireBytes
        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            _ = try AuthorPresentationWireCodec.decode(delta: badDeviceWire)
        }

        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            try AuthorPresentationDelta(streamID: value.streamID, viewID: value.viewID, sequence: 0, actorUserID: value.actorUserID,
                deviceID: value.deviceID, serverViewAgeMilliseconds: 0, batch: value.batch)
        }
    }

    @Test("pending requires bounded retry-after and admits independently authorized contexts")
    func pending() throws {
        let value = try fixture(), key = try #require(value.batch.results.first?.key)
        let batch = try ProfilePresentationBatchResponse(serverNowUnixMilliseconds: value.batch.serverNowUnixMilliseconds,
                                                          results: [.retryable(key)])
        for retry: Int64? in [nil, 0, 60_001] {
            #expect(throws: ResourceValidationError.invalidPresentationLease) {
                try AuthorPresentationDelta(streamID: value.streamID, viewID: value.viewID, sequence: 1, actorUserID: value.actorUserID,
                    deviceID: value.deviceID, serverViewAgeMilliseconds: 0, batch: batch, retryAfterMilliseconds: retry)
            }
        }
        let pending = try AuthorPresentationDelta(streamID: value.streamID, viewID: value.viewID, sequence: 1, actorUserID: value.actorUserID,
            deviceID: value.deviceID, serverViewAgeMilliseconds: 0, batch: batch, retryAfterMilliseconds: 1_000)
        #expect(try AuthorPresentationDelta.decode(pending.encoded()) == pending)
        #expect(try AuthorPresentationWireCodec.decode(delta: AuthorPresentationWireCodec.encode(delta: pending)) == pending)

        let other = try ProfilePresentationBatchResponse(serverNowUnixMilliseconds: batch.serverNowUnixMilliseconds,
            results: [.unavailable(.init(userID: key.userID, context: .relationship))])
        let mixed = try ProfilePresentationBatchResponse(serverNowUnixMilliseconds: batch.serverNowUnixMilliseconds,
            results: value.batch.results + other.results)
        let delta = try AuthorPresentationDelta(streamID: value.streamID, viewID: value.viewID, sequence: 1,
            actorUserID: value.actorUserID, deviceID: value.deviceID, serverViewAgeMilliseconds: 0, batch: mixed)
        #expect(try AuthorPresentationDelta.decode(delta.encoded()) == delta)
        #expect(try AuthorPresentationWireCodec.decode(delta: AuthorPresentationWireCodec.encode(delta: delta)) == delta)
        #expect(Set(delta.batch.results.map(\.key)).count == 2)
    }

    @Test("caller byte mutations do not change an immutable delta")
    func encodedValueSemantics() throws {
        let value = try fixture(), original = try value.encoded()
        var callerBytes = original
        callerBytes[0] ^= 1
        #expect(try value.encoded() == original && callerBytes != original)
        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            _ = try AuthorPresentationDelta.decode(callerBytes)
        }
        let roundTripped = try AuthorPresentationDelta.decode(original)
        #expect(roundTripped == value)
        #expect(try roundTripped.encoded() == original)
    }

    @Test("raw and decoded item budgets both reject oversized or trailing deltas")
    func limits() throws {
        let value = try fixture()
        var trailing = try value.encoded()
        trailing.append(0xFF)
        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            _ = try AuthorPresentationDelta.decode(trailing)
        }
        let oversized = Data(repeating: 0x41, count: AuthorPresentationDelta.maximumEncodedBytes + 1)
        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            _ = try AuthorPresentationDelta.decode(oversized)
        }
        let entries = (0..<17).map { _ in ProfilePresentationBatchEntry.unavailable(
            .init(userID: .init(uuid: UUID()), context: .relationship)) }
        let batch = try ProfilePresentationBatchResponse(serverNowUnixMilliseconds: value.batch.serverNowUnixMilliseconds, results: entries)
        #expect(throws: ResourceValidationError.invalidPresentationLease) {
            try AuthorPresentationDelta(streamID: value.streamID, viewID: value.viewID, sequence: 1, actorUserID: value.actorUserID,
                deviceID: value.deviceID, serverViewAgeMilliseconds: 0, batch: batch)
        }
    }

    @Test("monotonic view age is mandatory and bounded")
    func timingContract() throws {
        let value = try fixture()
        for age in [Int64(-1), 30_000, Int64.max] {
            #expect(throws: ResourceValidationError.invalidPresentationLease) {
                try AuthorPresentationDelta(streamID: value.streamID, viewID: value.viewID, sequence: 1,
                    actorUserID: value.actorUserID, deviceID: value.deviceID,
                    serverViewAgeMilliseconds: age, batch: value.batch)
            }
            var wire = try AuthorPresentationWireCodec.encode(delta: value)
            wire.serverViewAgeMs = age
            #expect(throws: ResourceValidationError.invalidPresentationLease) {
                _ = try AuthorPresentationWireCodec.decode(delta: wire)
            }
        }
    }

    private func fixture() throws -> AuthorPresentationDelta {
        let actor = UserID(uuid: UUID()), device = DeviceID(uuid: UUID()), room = RoomID(uuid: UUID())
        let key = ProfileViewLookupKey(userID: .init(uuid: UUID()), context: .room(room))
        let revision = try #require(ProfileRevision(rawValue: 1)), now = Date(timeIntervalSince1970: 2_000_000_000)
        let view = try ProfileView(userID: key.userID, publicIdentity: nil, avatar: nil, state: .hidden,
            revision: revision, visibilityRevision: revision)
        let lease = try PresentationAccessLease(actorUserID: actor, deviceID: device, key: key,
            profileRevision: revision, visibilityRevision: revision, contextRevision: 3,
            observedAt: now, validUntil: now.addingTimeInterval(120))
        return try .init(streamID: UUID(), viewID: UUID(), sequence: 1, actorUserID: actor, deviceID: device, roomID: room,
            batch: .init(serverNowUnixMilliseconds: 2_000_000_000_000,
                results: [.presentation(.init(view: view, lease: lease), avatar: nil)]))
    }
}
