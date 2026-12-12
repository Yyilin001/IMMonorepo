import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Pending resource send snapshot", .timeLimit(.minutes(1)))
struct PendingResourceSendSnapshotTests {
    @Test func recoveryClaimDoesNotCompleteUploadOrDoubleCountTheLastPart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let room = RoomID(uuid: UUID()), job = UUID()
        let store = try GRDBLocalSyncStore(databaseURL: root.appending(path: "local.sqlite"),
            installationBinding: .init(value: UUID()), userID: .init(uuid: UUID()))
        let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
            usage: .messageAttachment(room), contentType: "application/octet-stream", byteCount: 1000,
            checksum: .init(value: String(repeating: "a", count: 64)))
        _ = try await store.prepareMetadataResourceTransfer(id: job, request: request, localAssetID: .init())
        let locator = ResourceUploadLocator(home: .room(room), sessionID: try .init(uuid: UUID()))
        let expires = Date().addingTimeInterval(300)
        try await store.saveResourceSession(.init(locator: locator, mediaID: request.mediaID, generation: 1,
            state: .uploading, resourceState: .pending, expiresAt: expires), for: job)
        try await store.freezeMetadataSendIntent(.init(id: UUID(), roomID: room, clientMessageID: .init(uuid: UUID()),
            text: "", attachmentJobIDs: [job]))
        let owner = UUID()
        _ = try #require(try await store.claimResourceStep(id: job, owner: owner, now: Date()))
        #expect(try await store.resourceTransfer(id: job)?.nextAction == .status)
        let first = try #require(try await store.pendingResourceSendSnapshot(in: room, page: 0).preparing.first?.uploads.first)
        #expect(first.transferredBytes(attempt: nil) == 0)
        let attempt = ResourceTransferAttemptProgress(attemptID: UUID(), transferredBytes: 200, expectedBytes: 400, partNumber: 1)
        #expect(first.transferredBytes(attempt: attempt) == 200)
        try await store.saveResourceSession(.init(locator: locator, mediaID: request.mediaID, generation: 1,
            state: .uploading, resourceState: .pending, expiresAt: expires,
            confirmedParts: [.init(number: 1, byteCount: 400)]), for: job)
        let next = try #require(try await store.pendingResourceSendSnapshot(in: room, page: 0).preparing.first?.uploads.first)
        #expect(next.transferredBytes(attempt: attempt) == 400)
        #expect(next.transferredBytes(attempt: .init(attemptID: UUID(), transferredBytes: 100, expectedBytes: 600, partNumber: 2)) == 500)
        try await store.close()
    }

    @Test("mixed preparation, handoff and room scoped snapshots do not duplicate submitted rows")
    func mixedPreparationAndHandoff() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pending-resource-snapshot-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let room = RoomID(uuid: UUID()), otherRoom = RoomID(uuid: UUID()), user = UserID(uuid: UUID())
        let binding = LocalInstallationBinding(value: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "local.sqlite"),
            installationBinding: binding, userID: user)
        let uploadID = UUID()
        let upload = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
            usage: .messageAttachment(room), contentType: "image/png", byteCount: 3,
            checksum: .init(value: String(repeating: "a", count: 64)))
        _ = try await store.prepareMetadataResourceTransfer(id: uploadID, request: upload, localAssetID: .init())
        let uploadLocator = ResourceUploadLocator(home: .room(room), sessionID: try .init(uuid: UUID()))
        try await store.saveResourceSession(.init(locator: uploadLocator, mediaID: upload.mediaID, generation: 1,
            state: .completed, resourceState: .ready, expiresAt: Date().addingTimeInterval(300),
            bindableUntil: Date().addingTimeInterval(300)), for: uploadID)

        let importID = UUID()
        let imported = try ResourceImportRequest(operationID: .init(uuid: UUID()),
            source: .message(location: .init(roomID: otherRoom, messageID: .init(uuid: UUID())), mediaID: .init(uuid: UUID()), variantID: nil),
            targetUsage: .messageAttachment(room), targetMediaID: .init(uuid: UUID()))
        try await store.prepareResourceImport(id: importID, request: imported)
        let importLocator = ResourceImportLocator(home: .room(room), operationID: imported.operationID)
        try await store.seedResourceImportStatus(.init(locator: importLocator, mediaID: imported.targetMediaID, state: .processing, bindableUntil: nil), id: importID)

        let intent = try SendIntent(id: UUID(), roomID: room, clientMessageID: .init(uuid: UUID()),
            text: "mixed resources", attachmentJobIDs: [uploadID, importID])
        try await store.freezeMetadataSendIntent(intent)
        let otherIntent = try SendIntent(id: UUID(), roomID: otherRoom, clientMessageID: .init(uuid: UUID()),
            text: "other room", attachmentJobIDs: [])
        try await store.freezeMetadataSendIntent(otherIntent)

        let preparing = try await store.pendingResourceSendSnapshot(in: room, page: 0)
        #expect(preparing.preparing.count == 1)
        #expect(preparing.preparing[0].id == intent.id)
        #expect(preparing.preparing[0].completed == 1 && preparing.preparing[0].total == 2)
        #expect(preparing.preparing[0].isProcessing)
        #expect(preparing.submitted.isEmpty)
        #expect(!preparing.hasNext)

        try await store.seedResourceImportStatus(.init(locator: importLocator, mediaID: imported.targetMediaID, state: .ready,
            bindableUntil: Date().addingTimeInterval(300)), id: importID)
        let ready = try await store.pendingResourceSendSnapshot(in: room, page: 0)
        #expect(ready.preparing[0].completed == 2 && ready.preparing[0].total == 2)
        _ = try await store.handOffSendIntent(intent.id)
        _ = try await store.handOffSendIntent(otherIntent.id)

        let submitted = try await store.pendingResourceSendSnapshot(in: room, page: 0)
        #expect(submitted.preparing.isEmpty)
        #expect(submitted.submitted.map(\.id) == [intent.id])
        #expect(submitted.submitted[0].text == "mixed resources")
        let repeated = try await store.pendingResourceSendSnapshot(in: room, page: 0)
        #expect(repeated.submitted == submitted.submitted)
        #expect(repeated.submitted.count == 1)

        let other = try await store.pendingResourceSendSnapshot(in: otherRoom, page: 0)
        #expect(other.preparing.isEmpty)
        #expect(other.submitted.map(\.id) == [otherIntent.id])
        try await store.close()
        let offline = try GRDBLocalSyncStore(localReadOnlyDatabaseURL: directory.appending(path: "local.sqlite"),
            installationBinding: binding, userID: user)
        #expect(try await offline.pendingResourceSendSnapshot(in: room, page: 0).submitted == submitted.submitted)
        #expect(try await offline.submittedSendIntents(in: room) == submitted.submitted)
        try await offline.close()
    }
}
