@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
import Foundation
import IMV2Core
@testable import IMV2ServerInfrastructure
import Testing

@Suite("Authenticated user room directory cursor")
struct V2UserRoomDirectoryCursorTests {
    @Test("cursor cannot move between users, topologies or signing keys")
    func binding() throws {
        let codec = try V2UserRoomDirectoryCursorCodec(key: Data(repeating: 7, count: 32))
        let user = UserID(uuid: UUID()), after = RoomID(uuid: UUID())
        let token = try codec.encode(userID: user, topologyGeneration: "a", after: after)
        let position = try codec.decode(token, userID: user)
        #expect(position.after == after)
        #expect(throws: V2RoomRecoveryReadError.invalidCursor) {
            try codec.decode(token, userID: .init(uuid: UUID()))
        }
        #expect(position.topologyGeneration == "a")
        let other = try V2UserRoomDirectoryCursorCodec(key: Data(repeating: 8, count: 32))
        #expect(throws: V2RoomRecoveryReadError.invalidCursor) {
            try other.decode(token, userID: user)
        }
    }

    @Test func signedCursorIsBoundToTheOnlyStore() throws {
        let user = try UserID("00000000-0000-0000-0000-000000000001")
        let codec = try V2UserRoomDirectoryCursorCodec(key: Data(repeating: 7, count: 32))
        // Identical v1 payloads and signing key except for storeIndex (0 and 1).
        let local = "eyJ1c2VySUQiOiIwMDAwMDAwMC0wMDAwLTAwMDAtMDAwMC0wMDAwMDAwMDAwMDEiLCJ2ZXJzaW9uIjoxLCJ0b3BvbG9neSI6ImEiLCJzdG9yZUluZGV4IjowfQ==.wO1l5Wua1mhV6O5GJjulptWpucnEBnhQHJPQtsQ78us="
        let remote = "eyJ1c2VySUQiOiIwMDAwMDAwMC0wMDAwLTAwMDAtMDAwMC0wMDAwMDAwMDAwMDEiLCJ2ZXJzaW9uIjoxLCJ0b3BvbG9neSI6ImEiLCJzdG9yZUluZGV4IjoxfQ==.7Im4W6Z7jmiNKcBQNuKD99mp6lC8eAVHBCCwXFt1YHk="
        #expect(try codec.decode(local, userID: user).topologyGeneration == "a")
        #expect(throws: V2RoomRecoveryReadError.invalidCursor) { try codec.decode(remote, userID: user) }
    }

    @Test("tampered and oversized cursors fail before scan position is trusted")
    func malformed() throws {
        let codec = try V2UserRoomDirectoryCursorCodec(key: Data(repeating: 7, count: 32))
        let user = UserID(uuid: UUID())
        let token = try codec.encode(userID: user, topologyGeneration: "a", after: nil)
        for malformed in ["", token + ".", "A" + token.dropFirst(), String(repeating: "a", count: 2049)] {
            #expect(throws: V2RoomRecoveryReadError.invalidCursor) {
                try codec.decode(malformed, userID: user)
            }
        }
    }
}
