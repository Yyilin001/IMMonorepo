@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("Authenticated user room directory cursor")
struct UserRoomDirectoryCursorTests {
    @Test("cursor cannot move between users, topologies or signing keys")
    func binding() throws {
        let codec = try UserRoomDirectoryCursorCodec(key: Data(repeating: 7, count: 32))
        let user = UserID(uuid: UUID()), after = RoomID(uuid: UUID())
        let token = try codec.encode(userID: user, topologyGeneration: "a", after: after)
        let position = try codec.decode(token, userID: user)
        #expect(position.after == after)
        #expect(throws: RoomRecoveryReadError.invalidCursor) {
            try codec.decode(token, userID: .init(uuid: UUID()))
        }
        #expect(position.topologyGeneration == "a")
        let other = try UserRoomDirectoryCursorCodec(key: Data(repeating: 8, count: 32))
        #expect(throws: RoomRecoveryReadError.invalidCursor) {
            try other.decode(token, userID: user)
        }
    }

    @Test func signedCursorIsBoundToTheOnlyStore() throws {
        let user = try UserID("00000000-0000-0000-0000-000000000001")
        let codec = try UserRoomDirectoryCursorCodec(key: Data(repeating: 7, count: 32))
        // Identical v1 payloads and signing key except for storeIndex (0 and 1).
        let local = "eyJ1c2VySUQiOiIwMDAwMDAwMC0wMDAwLTAwMDAtMDAwMC0wMDAwMDAwMDAwMDEiLCJ2ZXJzaW9uIjoxLCJ0b3BvbG9neSI6ImEiLCJzdG9yZUluZGV4IjowfQ==.yc04MbA8KmQWhlAdM6x0JeQ5bL1cRXj/VdWdcy6c87Y="
        let remote = "eyJ1c2VySUQiOiIwMDAwMDAwMC0wMDAwLTAwMDAtMDAwMC0wMDAwMDAwMDAwMDEiLCJ2ZXJzaW9uIjoxLCJ0b3BvbG9neSI6ImEiLCJzdG9yZUluZGV4IjoxfQ==.inu3yA1ybKFtcm34GZz25o+MIoDFBWPTo+aD8CFK4+U="
        #expect(try codec.decode(local, userID: user).topologyGeneration == "a")
        #expect(throws: RoomRecoveryReadError.invalidCursor) { try codec.decode(remote, userID: user) }
    }

    @Test("tampered and oversized cursors fail before scan position is trusted")
    func malformed() throws {
        let codec = try UserRoomDirectoryCursorCodec(key: Data(repeating: 7, count: 32))
        let user = UserID(uuid: UUID())
        let token = try codec.encode(userID: user, topologyGeneration: "a", after: nil)
        for malformed in ["", token + ".", "A" + token.dropFirst(), String(repeating: "a", count: 2049)] {
            #expect(throws: RoomRecoveryReadError.invalidCursor) {
                try codec.decode(malformed, userID: user)
            }
        }
    }
}
