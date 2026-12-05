import Crypto
import Foundation
import GRDB
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Account local store ownership", .timeLimit(.minutes(1)))
struct AccountLocalStoreOwnerTests {
    @Test("closing an old A object cannot close a new A session or erase its outbox")
    func lateCloseIsObjectScoped() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let owner = fixture.owner()
        let a = try await owner.open(accountID: .init("account-a"))
        let original = try await persistDurableMessage(in: a, roomID: .init("room"), clientMessageID: .init("first-a"), text: "first-a")
        try await owner.close(a)
        let b = try await owner.open(accountID: .init("account-b"))
        try await owner.close(b)
        let newA = try await owner.open(accountID: .init("account-a"))
        #expect(newA !== a)
        try await owner.close(a)
        #expect(try await savedDurableMessages(in: newA) == [original])
        await #expect(throws: DatabaseError.self) { try await persistDurableMessage(in: a, roomID: .init("room"), clientMessageID: .init("stale"), text: "stale") }
        try await persistDurableMessage(in: newA, roomID: .init("room"), clientMessageID: .init("new-a"), text: "new-a")
        #expect(try await savedDurableMessages(in: newA).count == 2)
        try await owner.close(newA)
    }

    @Test("concurrent opens share one pair of pools")
    func concurrentOpenIsSingleFlight() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let owner = fixture.owner()
        let stores = try await withThrowingTaskGroup(of: GRDBLocalSyncStore.self) { group in
            for _ in 0..<20 { group.addTask { try await owner.open(accountID: .init("account-a")) } }
            var values: [GRDBLocalSyncStore] = []
            for try await store in group { values.append(store) }
            return values
        }
        let first = try #require(stores.first)
        #expect(stores.allSatisfy { $0 === first })
        try await owner.close(first)
    }

    @Test("an unavailable installation key fails open without creating an account store")
    func protectedDataFailureDoesNotOpen() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        await fixture.binding.setUnavailable()
        let owner = fixture.owner()
        await #expect(throws: LocalStoreBootstrapError.installationBindingUnavailable) { _ = try await owner.open(accountID: .init("account-a")) }
    }

    @Test("accounts open isolated directories and the root is excluded from backup")
    func accountsAreIsolated() async throws {
        let fixture = try Fixture()
        defer { fixture.removeFiles() }
        let owner = fixture.owner()
        let a = try await owner.open(accountID: .init("account-a"))
        try await persistDurableMessage(in: a, roomID: .init("room"), clientMessageID: .init("only-a"), text: "only-a")
        let aScope = try await owner.scope(for: a)
        try await owner.close(a)
        let b = try await owner.open(accountID: .init("account-b"))
        #expect(try await savedDurableMessages(in: b).isEmpty)
        #expect(try await owner.scope(for: b).directory != aScope.directory)
        #if canImport(Darwin)
        #expect(try fixture.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #endif
        try await owner.close(b)
    }


}

private struct Fixture {
    let directory: URL
    let root: URL
    let binding = OwnerBindingStore()
    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "im-account-owner-" + UUID().uuidString)
        root = directory.appending(path: "accounts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func owner() -> AccountLocalStoreOwner {
        .init(root: root, cacheRoot: directory.appending(path: "caches"), bootstrapper: .init(bindingStore: binding))
    }
    func removeFiles() { try? FileManager.default.removeItem(at: directory) }
}
private actor OwnerBindingStore: InstallationBindingStore {
    private var value: LocalInstallationBinding? = .init(value: UUID())
    private var unavailable = false
    func load() throws -> LocalInstallationBinding? {
        if unavailable { throw InstallationBindingStoreError.unavailable }
        return value
    }
    func save(_ binding: LocalInstallationBinding) { value = binding }
    func delete() { value = nil }
    func setUnavailable() { unavailable = true }
}
