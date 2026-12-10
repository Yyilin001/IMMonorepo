import Foundation
import IMCore
import IMRealtimeProtocol
import Testing
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

@Suite("Strict profile security invalidations")
struct ProfileSecurityInvalidationTests {
    @Test(arguments: ["deleted", "suspended", "hidden"])
    func explicitSecurityStatesAreAccepted(_ state: String) throws {
        let record = try record(state: state)
        let invalidation = try ClientProfileInvalidation(record: record)
        #expect(invalidation.state.rawValue == state)
        #expect(invalidation.minimumRevision.rawValue == 2)
    }

    @Test(arguments: [nil, "active", "unknown"] as [String?])
    func oldOrUnknownStateCannotAdvanceSync(_ state: String?) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "strict-profile-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBLocalSyncStore(databaseURL: root.appending(path: "client.sqlite"),
            installationBinding: .init(value: UUID()))
        let before = try await store.cursor()
        await #expect(throws: ClientProjectionError.invalidMessagePayload) {
            _ = try await store.apply(.init(generation: 1, records: [record(state: state)],
                nextSyncToken: .init("strict-next"), receipt: .init("strict-receipt"),
                hasMore: false, capabilityProfile: "base"))
        }
        #expect(try await store.cursor() == before)
        #expect(try await store.pendingProfileInvalidations(limit: 10).isEmpty)
        try await store.close()
    }

    private func record(state: String?) throws -> ClientSyncRecord {
        var wire = IMPersonalSyncPayload()
        wire.profileInvalidation.userID = try UserID(uuid: UUID()).requireWireBytes()
        wire.profileInvalidation.minimumProfileRevision = 2
        switch state {
        case nil: wire.profileInvalidation.profileState = .unspecified
        case "active": wire.profileInvalidation.profileState = .active
        case "deleted": wire.profileInvalidation.profileState = .deleted
        case "suspended": wire.profileInvalidation.profileState = .suspended
        case "hidden": wire.profileInvalidation.profileState = .hidden
        default: wire.profileInvalidation.profileState = .UNRECOGNIZED(999)
        }
        return try .init(sequence: 1, sourceEventID: .init(uuid: UUID()), projectionKind: "profile_invalidation",
                         payload: wire.serializedDeterministicData())
    }
}
