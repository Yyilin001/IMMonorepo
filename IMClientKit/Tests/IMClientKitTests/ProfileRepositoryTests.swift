import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("profile repository")
struct ProfileRepositoryTests {
    @Test("hydration rejects a partial response and purges an unavailable cached profile")
    func handlesCompleteResultsOnly() async throws {
        let userID: UserID = try .init("00000000-0000-0000-0000-000000000a71")
        let otherUserID: UserID = try .init("00000000-0000-0000-0000-000000000a72")
        let key = ProfileViewLookupKey(userID: userID, context: .directConversation)
        let store = ProfileProjectionStore()
        let partialReader = ProfileViewReader(results: [.unavailable(key: key)])
        let partialRepository = ProfileRepository(store: store, reader: partialReader)
        await #expect(throws: ProfileRepositoryError.invalidResponse) {
            _ = try await partialRepository.hydrate([key, .init(userID: otherUserID, context: .directConversation)])
        }

        let existing = try profile(userID: userID, revision: 1)
        await store.seed(existing)
        let repository = ProfileRepository(store: store, reader: ProfileViewReader(results: [.unavailable(key: key)]))
        #expect(try await repository.hydrate([key]) == Set([userID]))
        let removed = await store.profile(userID)
        #expect(removed == nil)
        #expect(await store.batchApplicationCount() == 1)
    }

    @Test("explicit direct demand resolves an invalidation only after accepted persistence")
    func explicitDemandResolvesInvalidations() async throws {
        let userID: UserID = try .init("00000000-0000-0000-0000-000000000a73")
        let view = try profile(userID: userID, revision: 4)
        let store = ProfileProjectionStore(invalidations: [
            .init(userID: userID, minimumRevision: try #require(ProfileRevision(rawValue: 4)))
        ])
        let key = ProfileViewLookupKey(userID: userID, context: .directConversation)
        let repository = ProfileRepository(store: store, reader: ProfileViewReader(results: [.profile(key: key, view: view)]))

        #expect(try await repository.hydrate([.init(userID: userID, context: .directConversation)]) == Set([userID]))
        let persisted = await store.profile(userID)
        #expect(persisted == view)
        let resolved = try await repository.resolve(userID: userID, surface: .directConversation)
        #expect(resolved.displayName == "已读取")
    }

    @Test("an authorized context wins over an unavailable context for the same user")
    func authorizedContextWinsWithinBatch() async throws {
        let userID: UserID = try .init("00000000-0000-0000-0000-000000000a74")
        let roomID: RoomID = try .init("00000000-0000-0000-0000-000000000a75")
        let direct = ProfileViewLookupKey(userID: userID, context: .directConversation)
        let room = ProfileViewLookupKey(userID: userID, context: .room(roomID))
        let view = try profile(userID: userID, revision: 2)
        let store = ProfileProjectionStore()
        let repository = ProfileRepository(
            store: store,
            reader: ProfileViewReader(results: [.profile(key: direct, view: view), .unavailable(key: room)])
        )

        _ = try await repository.hydrate([direct, room])

        #expect(await store.profile(userID) == view)
        #expect(await store.batchApplicationCount() == 1)
    }

    private func profile(userID: UserID, revision: UInt64) throws -> ProfileView {
        try .init(
            userID: userID,
            publicIdentity: .init(userID: userID, handle: .init("profile_user"), displayName: "已读取", accountKind: .regular),
            avatar: nil,
            state: .active,
            revision: try #require(ProfileRevision(rawValue: revision)),
            visibilityRevision: try #require(ProfileRevision(rawValue: 1))
        )
    }
}

private actor ProfileProjectionStore: ClientProfileProjectionStore {
    private var profiles: [UserID: ProfileView] = [:]
    private var invalidations: [ProfileInvalidation]
    private var appliedBatchCount = 0

    init(invalidations: [ProfileInvalidation] = []) {
        self.invalidations = invalidations
    }

    func profileView(userID: UserID) -> ProfileView? { profiles[userID] }
    func profileViews(userIDs: [UserID]) -> [UserID: ProfileView] {
        Dictionary(uniqueKeysWithValues: userIDs.compactMap { userID in
            profiles[userID].map { (userID, $0) }
        })
    }
    func saveProfileView(_ profile: ProfileView) {
        profiles[profile.userID] = profile
        invalidations.removeAll { $0.userID == profile.userID && $0.minimumRevision <= profile.revision }
    }
    func markProfileUnavailable(userID: UserID) {
        profiles.removeValue(forKey: userID)
        invalidations.removeAll { $0.userID == userID }
    }
    func applyProfileViewResults(_ results: [ProfileViewLookupResult]) {
        appliedBatchCount += 1
        let batch = ProfileViewResultBatch(results)
        for profile in batch.profiles.values { saveProfileView(profile) }
        for userID in batch.unavailableUserIDs.subtracting(batch.profiles.keys) {
            markProfileUnavailable(userID: userID)
        }
    }
    func pendingProfileInvalidations(limit: Int) -> [ProfileInvalidation] {
        Array(invalidations.prefix(limit))
    }
    func seed(_ profile: ProfileView) { profiles[profile.userID] = profile }
    func profile(_ userID: UserID) -> ProfileView? { profiles[userID] }
    func batchApplicationCount() -> Int { appliedBatchCount }
}

private struct ProfileViewReader: ProfileViewReading {
    let results: [ProfileViewLookupResult]
    func readProfileViews(_: [ProfileViewLookupKey]) async throws -> [ProfileViewLookupResult] { results }
}
