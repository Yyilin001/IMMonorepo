import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Profile presentation activation and context")
struct ProfilePresentationRepositoryTests {
    @Test func committedNameInvalidationRequiresFreshDisplayAuthorization() async throws {
        let actorID = UserID(uuid: UUID()), device = DeviceID(uuid: UUID()), user = UserID(uuid: UUID())
        let key = ProfileViewLookupKey(userID: user, context: .relationship)
        let reader = PresentationReader(actorID: actorID, device: device, allowed: key)
        let repository = ProfilePresentationRepository(actorUserID: actorID, deviceID: device, reader: reader)
        let activation = await repository.activate()
        #expect(try await repository.presentation(for: key, activation: activation) != nil)
        await repository.invalidateEditedName(.group(.init(uuid: UUID())))
        #expect(await repository.cachedPresentation(for: key, activation: activation) != nil)
        await repository.invalidateEditedName(.contact(user))
        #expect(await repository.cachedPresentation(for: key, activation: activation) == nil)
        #expect(try await repository.presentation(for: key, activation: activation) != nil)
        #expect(await reader.batches == 2)
        await repository.endAllActivations()
    }
    @Test func unavailableContextDoesNotRevokeAnotherContextAndPageReentryReauthorizes() async throws {
        let actorID = try UserID(UUID().uuidString), device = try DeviceID(UUID().uuidString), user = try UserID(UUID().uuidString)
        let allowed = ProfileViewLookupKey(userID: user, context: .relationship)
        let denied = ProfileViewLookupKey(userID: user, context: .room(try .init(UUID().uuidString)))
        let reader = PresentationReader(actorID: actorID, device: device, allowed: allowed)
        let repository = ProfilePresentationRepository(actorUserID: actorID, deviceID: device, reader: reader)
        let first = await repository.activate()
        async let visible = repository.presentation(for: allowed, activation: first)
        async let unavailable = repository.presentation(for: denied, activation: first)
        #expect(try await visible?.view.userID == user)
        #expect(try await unavailable == nil)
        #expect(await repository.cachedPresentation(for: allowed, activation: first) != nil)
        #expect(await reader.batches == 1)
        await repository.deactivate(first)
        #expect(await repository.cachedPresentation(for: allowed, activation: first) == nil)
        let second = await repository.activate()
        #expect(await repository.cachedPresentation(for: allowed, activation: second) == nil)
        #expect(try await repository.presentation(for: allowed, activation: second) != nil)
        #expect(await reader.batches == 2)
        await repository.endAllActivations()
        #expect(await repository.cachedPresentation(for: allowed, activation: second) == nil)
    }
}

private actor PresentationReader: ProfilePresentationReading {
    let actorID: UserID
    let device: DeviceID
    let allowed: ProfileViewLookupKey
    var batches = 0
    init(actorID: UserID, device: DeviceID, allowed: ProfileViewLookupKey) { self.actorID = actorID; self.device = device; self.allowed = allowed }
    func readPresentations(_ keys: [ProfileViewLookupKey]) async throws -> ProfilePresentationBatch {
        batches += 1
        let now = Date()
        let revision = ProfileRevision(rawValue: 1)!
        let view = try ProfileView(userID: allowed.userID, publicIdentity: .init(userID: allowed.userID, handle: .init("resource_test"), displayName: "Authorized", accountKind: .regular), avatar: nil, state: .active, revision: revision, visibilityRevision: revision)
        let lease = try PresentationAccessLease(actorUserID: actorID, deviceID: device, key: allowed, profileRevision: revision, visibilityRevision: revision, contextRevision: 1, observedAt: now, validUntil: now.addingTimeInterval(300))
        return .init(presentations: keys.contains(allowed) ? [allowed: try .init(view: view, lease: lease)] : [:], unavailable: Set(keys.filter { $0 != allowed }), serverNow: now)
    }
}
