import Foundation
import IMCore
import Testing
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

struct ResourceUploadCancellationTests {
    @Test("resource upload cancellation stops each business stage and retains the recoverable journal", arguments: [-1, 0, 1, 2, 3, 4])
    func cancellationBoundary(stage: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLocalSyncStore(databaseURL: directory.appendingPathComponent("db.sqlite"), installationBinding: .init(value: UUID()), userID: .init(uuid:UUID()))
        let id = UUID(), room = RoomID(uuid: UUID())
        let file = directory.appendingPathComponent(id.uuidString)
        try Data("abc".utf8).write(to: file)
        let input = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
            usage: .messageAttachment(room), contentType: "text/plain", byteCount: 3,
            checksum: .init(value: ResourceFileDigest.sha256(fileURL: file, expectedByteCount: 3)))
        let resources = try await makeResourceTestCenter(store: store, root: directory)
        try await importTestResourceSource(center: resources, source: file, id: .init(id), request: input)
        let control = try CancellingResourceUpload(stage: stage, input: input, room: room)
        let engine = ResourceTransferEngine(store: store, control: control, executor: control, resources: resources)
        do {
            _ = try await engine.prepare(id: id, request: input, localAssetID: .init(id))
            let work = Task {
                if stage == -1 { withUnsafeCurrentTask { $0?.cancel() } }
                for _ in 0..<5 {
                    let job = try await engine.resume(id: id)
                    if job.retryAt > Date() { try await Task.sleep(for: .seconds(job.retryAt.timeIntervalSinceNow)) }
                }
                return try await engine.resume(id: id)
            }
            await #expect(throws: CancellationError.self) { try await work.value }
            #expect(await control.calls == Array(["create", "target", "transfer", "finalize", "status"].prefix(stage + 1)))
            let saved = try #require(try await store.resourceTransfer(id: id))
            #expect(saved.request == input && saved.stage != .ready)
            #expect(!saved.cancellationRequested)
            #expect(try Data(contentsOf: file) == Data("abc".utf8))
            #expect(try await store.resourceSendPayloads().isEmpty)
            await engine.close(); await resources.close()
            try await store.close()
        } catch { await engine.close(); await resources.close(); try? await store.close(); throw error }
    }
}

private actor CancellingResourceUpload: ResourceUploadControlling, ResourcePlanExecuting {
    let stage: Int
    let input: ResourceUploadRequest
    let created: ResourceUploadSession
    private(set) var calls: [String] = []

    init(stage: Int, input: ResourceUploadRequest, room: RoomID) throws {
        self.stage = stage; self.input = input
        created = try .init(locator: .init(home: .room(room), sessionID: .init(uuid: UUID())),
            mediaID: input.mediaID, generation: 1, state: .created, resourceState: .pending,
            expiresAt: Date().addingTimeInterval(600))
    }

    private func record(_ name: String) {
        let index = calls.count
        calls.append(name)
        if index == stage { withUnsafeCurrentTask { $0?.cancel() } }
    }

    func create(_ request: ResourceUploadRequest) -> ResourceUploadSession {
        #expect(request == input)
        record("create")
        return created
    }

    func target(_ session: ResourceUploadSession) throws -> ResourceTransferPlan? {
        #expect(session == created)
        record("target")
        return try ResourceTransferPlan(mode: .httpPut, url: #require(URL(string: "https://resource.invalid/upload")),
            expiresAt: created.expiresAt, expectedByteCount: input.byteCount, checksum: input.checksum)
    }

    func upload(fileURL: URL, plan: ResourceTransferPlan) throws {
        #expect(try Data(contentsOf: fileURL) == Data("abc".utf8))
        #expect(plan.checksum == input.checksum)
        record("transfer")
    }

    func finalize(_ session: ResourceUploadSession) throws -> ResourceUploadSession {
        #expect(session == created)
        record("finalize")
        return try .init(locator: created.locator, mediaID: input.mediaID, generation: 1,
            state: .completed, resourceState: .scanning, expiresAt: created.expiresAt)
    }

    func status(_ locator: ResourceUploadLocator) throws -> ResourceUploadSession {
        #expect(locator == created.locator)
        record("status")
        return try .init(locator: locator, mediaID: input.mediaID, generation: 1,
            state: .completed, resourceState: .ready, expiresAt: created.expiresAt,
            bindableUntil: created.expiresAt)
    }

    func cancel(_ session: ResourceUploadSession) throws -> ResourceUploadSession {
        Issue.record("local task cancellation must not fabricate a remote cancellation request")
        throw ResourceJournalError.conflict
    }
}
