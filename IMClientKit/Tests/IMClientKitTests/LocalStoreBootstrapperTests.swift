import Foundation
import GRDB
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import IMCore
import Testing

@Suite("local-store installation binding")
struct LocalStoreBootstrapperTests {
    @Test("a database without its device-only binding is discarded before opening")
    func missingBindingDiscardsImportedDatabase() async throws {
        let url = temporaryBootstrapDatabaseURL()
        try await persistPendingCommand(in: url, binding: .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000601")!))
        let bindingStore = InMemoryInstallationBindingStore()
        let replacement = LocalInstallationBinding(value: UUID(uuidString: "00000000-0000-0000-0000-000000000602")!)
        let bootstrapper = LocalStoreBootstrapper(bindingStore: bindingStore, makeBinding: { replacement })

        let store = try await bootstrapper.open(databaseURL: url, userID: .init("binding-user"))

        #expect(try await savedDurableMessages(in: store).isEmpty)
        #expect(try await #require(store.messageSearchDatabasePool).read { db in try !db.tableExists("imported_search_probe") })
        #expect(try await bindingStore.load() == replacement)
    }

    @Test("an existing device binding rejects a copied database with another binding")
    func mismatchedBindingDiscardsImportedDatabase() async throws {
        let url = temporaryBootstrapDatabaseURL()
        try await persistPendingCommand(in: url, binding: .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000603")!))
        let trusted = LocalInstallationBinding(value: UUID(uuidString: "00000000-0000-0000-0000-000000000604")!)
        let bindingStore = InMemoryInstallationBindingStore(binding: trusted)
        let bootstrapper = LocalStoreBootstrapper(bindingStore: bindingStore)

        let store = try await bootstrapper.open(databaseURL: url, userID: .init("binding-user"))

        #expect(try await savedDurableMessages(in: store).isEmpty)
        #expect(try await #require(store.messageSearchDatabasePool).read { db in try !db.tableExists("imported_search_probe") })
        #expect(try await bindingStore.load() == trusted)
    }

    @Test("the same installation binding preserves a local outbox across reopen")
    func matchingBindingPreservesDatabase() async throws {
        let url = temporaryBootstrapDatabaseURL()
        let binding = LocalInstallationBinding(value: UUID(uuidString: "00000000-0000-0000-0000-000000000605")!)
        let bindingStore = InMemoryInstallationBindingStore()
        let bootstrapper = LocalStoreBootstrapper(bindingStore: bindingStore, makeBinding: { binding })
        let first = try await bootstrapper.open(databaseURL: url, userID: .init("binding-user"))
        let command = try await persistDurableMessage(in: first,
            roomID: .init("00000000-0000-0000-0000-000000000606"),
            clientMessageID: .init("00000000-0000-0000-0000-000000000607"), text: "device-local")

        let reopened = try await bootstrapper.open(databaseURL: url, userID: .init("binding-user"))

        #expect(try await savedDurableMessages(in: reopened) == [command])
    }

    @Test("temporary Keychain unavailability leaves the database untouched")
    func unavailableBindingDoesNotResetDatabase() async throws {
        let url = temporaryBootstrapDatabaseURL()
        try await persistPendingCommand(in: url, binding: .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000608")!))
        let bindingStore = InMemoryInstallationBindingStore(loadError: .unavailable)
        let bootstrapper = LocalStoreBootstrapper(bindingStore: bindingStore)

        await #expect(throws: LocalStoreBootstrapError.installationBindingUnavailable) {
            _ = try await bootstrapper.open(databaseURL: url, userID: .init("binding-user"))
        }
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: LocalDatabaseArtifacts(primary: url).search.path))
    }

    private func persistPendingCommand(in url: URL, binding: LocalInstallationBinding) async throws {
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: .init("binding-user"))
        try await persistDurableMessage(in: store,
            roomID: .init("00000000-0000-0000-0000-000000000609"),
            clientMessageID: .init("00000000-0000-0000-0000-000000000610"), text: "untrusted")
        try await #require(store.messageSearchDatabasePool).write { db in
            try db.execute(sql: "CREATE TABLE imported_search_probe (body TEXT)")
            try db.execute(sql: "INSERT INTO imported_search_probe VALUES ('untrusted search body')")
        }
        try await store.close()
    }
}

private actor InMemoryInstallationBindingStore: InstallationBindingStore {
    private var binding: LocalInstallationBinding?
    private let loadError: InstallationBindingStoreError?

    init(binding: LocalInstallationBinding? = nil, loadError: InstallationBindingStoreError? = nil) {
        self.binding = binding
        self.loadError = loadError
    }

    func load() throws -> LocalInstallationBinding? {
        if let loadError { throw loadError }
        return binding
    }

    func save(_ binding: LocalInstallationBinding) { self.binding = binding }
    func delete() { binding = nil }
}

private func temporaryBootstrapDatabaseURL() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "im-bootstrap-\(UUID().uuidString).sqlite")
}
