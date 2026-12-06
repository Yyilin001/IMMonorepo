import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
struct ParticipantBasicInfoTests {
    @Test("participant cache keeps the newest revision and resource identity")
    func cacheKeepsNewestRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "im-participant-cache-\(UUID())")
        let local = try GRDBLocalSyncStore(databaseURL: root.appending(path: "store.sqlite"),
                                           installationBinding: .init(value: UUID()))
        defer { try? FileManager.default.removeItem(at: root) }
        let room = RoomID(uuid: UUID()), user = UserID(uuid: UUID())
        let media = MediaID(uuid: UUID())

        try await local.saveParticipantBasicInfo([
            ParticipantBasicInfo(userID: user, roomID: room, displayName: "新昵称",
                  avatar: .init(home: .account(user), mediaID: media), revision: 2)
        ])
        let initial = try await local.participantBasicInfo(roomID: room, userIDs: [user])
        #expect(initial[user]?.displayName == "新昵称")
        #expect(initial[user]?.avatar?.mediaID == media)

        try await local.saveParticipantBasicInfo([
            ParticipantBasicInfo(userID: user, roomID: room, displayName: "旧昵称", revision: 1)
        ])
        let afterOldWrite = try await local.participantBasicInfo(roomID: room, userIDs: [user])
        #expect(afterOldWrite[user]?.displayName == "新昵称")
        #expect(afterOldWrite[user]?.avatar?.mediaID == media)

        try await local.saveParticipantBasicInfo([
            ParticipantBasicInfo(userID: user, roomID: room, displayName: "更新昵称", revision: 3)
        ])
        let afterNewWrite = try await local.participantBasicInfo(roomID: room, userIDs: [user])
        #expect(afterNewWrite[user]?.displayName == "更新昵称")
        #expect(afterNewWrite[user]?.avatar == nil)

        try await local.close()
    }
}
