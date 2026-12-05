import Foundation
import IMCore
import Testing
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

@Suite("Own profile allowed local snapshot")
struct OwnProfileReadTests {
    private func fixture(revision: UInt64) throws -> (GRDBLocalSyncStore, UserID, ProfileView) {
        let user = UserID(uuid: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "own-profile-read-\(UUID()).sqlite"),
            installationBinding: .init(value: UUID()), userID: user)
        return (store, user, try snapshot(user, revision))
    }
    private func snapshot(_ user: UserID, _ revision: UInt64) throws -> ProfileView {
        try .init(userID: user, publicIdentity: .init(userID: user, handle: .init("profile_read"), displayName: "Name", accountKind: .regular),
                  avatar: nil, state: .active, revision: .init(rawValue: revision)!, visibilityRevision: .init(rawValue: revision)!)
    }
    @Test("local confirmed profile returns without starting a network lookup")
    func localFirstNeverWaitsForNetwork() async throws {
        let (store, user, profile) = try fixture(revision: 12)
        try await store.saveOwnProfileSnapshot(profile)
        let reader = OwnReadManager(result: .failure(OwnProfileClientError.networkFailure))
        let service = ProfileIntentService(store: store, accountID: user, manager: reader)
        #expect(try await service.currentProfile() == profile)
        #expect(await reader.calls() == 0)
        await #expect(throws: OwnProfileClientError.networkFailure) { try await service.refreshProfile() }
        #expect(try await service.localProfile() == profile)
        #expect(await reader.calls() == 1)
        try await store.close()
    }
    @Test("late revision 11 cannot replace confirmed revision 12")
    func refreshReturnsNewestConfirmedSnapshot() async throws {
        let (store, user, current) = try fixture(revision: 12)
        try await store.saveOwnProfileSnapshot(current)
        let reader = OwnReadManager(result: .success(try snapshot(user, 11)))
        let service = ProfileIntentService(store: store, accountID: user, manager: reader)
        #expect(try await service.refreshProfile() == current)
        #expect(try await service.localProfile() == current)
        try await store.close()
    }
    @Test("no local snapshot and foreign account response remain explicit failures")
    func missingAndForeignAccountDoNotBecomeCachedSuccess() async throws {
        let (store, user, _) = try fixture(revision: 1)
        let unavailable = ProfileIntentService(store: store, accountID: user, manager: OwnReadManager(result: .failure(OwnProfileClientError.authorizationUnavailable)))
        #expect(try await unavailable.localProfile() == nil)
        await #expect(throws: OwnProfileClientError.authorizationUnavailable) { try await unavailable.currentProfile() }
        let foreign = ProfileIntentService(store: store, accountID: user, manager: OwnReadManager(result: .success(try snapshot(UserID(uuid: UUID()), 1))))
        await #expect(throws: OperationWorkError.accountMismatch) { try await foreign.refreshProfile() }
        #expect(try await foreign.localProfile() == nil)
        try await store.close()
    }
}
private actor OwnReadManager: OwnProfileManaging {
    private let result: Result<ProfileView, any Error>
    private var count = 0
    init(result: Result<ProfileView, any Error>) { self.result = result }
    func calls() -> Int { count }
    func currentProfile() throws -> ProfileView { count += 1; return try result.get() }
    func patchProfile(_ command: ProfileUpdateCommand) throws -> ProfileUpdateResult { throw OperationWorkError.invalidTransition }
    func recoverProfile(_ request: ProfileOperationRecoveryRequest) throws -> ProfileOperationRecoveryResult { throw OperationWorkError.invalidTransition }
}
