import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMApp

// Test doubles that exercise presentation or command behavior do not acquire
// filesystem access. Original-lifetime tests use the real fixture below.
extension ConversationAttachmentStaging {
    func stageNormalizedPhoto(_ photo: NormalizedPhoto, purpose: LocalResourceAssetPurpose) async throws -> StagedConversationAttachment { throw ResourceStorageError.unavailable }
    func selectedAttachments(purpose: LocalResourceAssetPurpose) async throws -> [StagedConversationAttachment] { [] }
    func borrow(_ context: LocalResourceReadContext) async throws -> ResourceFileLease { throw ResourceStorageError.unavailable }
}

@MainActor
struct OriginalResourceTestFixture {
    let scope: AccountStorageScope
    let store: GRDBLocalSyncStore
    let resources: ResourceCenter
    let stager: FileConversationAttachmentStager
    static let binding = LocalInstallationBinding(value: UUID(uuidString: "183501E1-2C63-481A-BFE6-E31341446A75")!)
    init(root: URL, scope: AccountStorageScope? = nil,
         policy: ConversationAttachmentStagingPolicy = .standard, byteBudget: Int64 = 512 * 1_024 * 1_024,
         protection: any ResourceFileProtectionWriting = SystemResourceFileProtectionWriter()) async throws {
        self.scope = scope ?? .init(incarnation: UUID(), accountID: .init(uuid: UUID()), directory: root, cacheDirectory: root.appending(path: "cache-scope"))
        store = try .init(databaseURL: self.scope.database.primary, installationBinding: Self.binding, userID: self.scope.accountID)
        resources = try await .make(scope: self.scope, store: store, policy: .testBounded(byteBudget), protection: protection)
        stager = .init(resources: resources, policy: policy)
    }
    func read(_ context: LocalResourceReadContext) async throws -> Data {
        let lease = try await stager.borrow(context)
        do { let data = try Data(contentsOf: lease.fileURL); await lease.release(); return data }
        catch { await lease.release(); throw error }
    }
    func close() async throws {
        await stager.close(); await resources.close(); try await store.close()
    }
}

@MainActor
func makeAppResourceTestCenter(store: GRDBLocalSyncStore, root: URL) async throws -> ResourceCenter {
    let user = try await store.resourceFileJournal().accountID()
    return try await .make(scope: .init(incarnation: UUID(), accountID: user, directory: root, cacheDirectory: root.appending(path: "cache-scope")), store: store)
}
