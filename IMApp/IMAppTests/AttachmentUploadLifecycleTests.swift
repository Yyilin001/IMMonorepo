import Foundation
import IMClientKit
import IMCore
import Testing
@testable import IMApp

@MainActor
struct AttachmentUploadLifecycleTests {
    @Test("account upload close drains file readers before staging cleanup", arguments: [false, true])
    func closeUpload(cancelCaller: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "im-upload-close-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source.txt")
        try Data([1]).write(to: source)
        let fixture = try await OriginalResourceTestFixture(root: root)
        let stager = fixture.stager
        let attachment = try await stager.stageImportedFile(at: source, purpose: .messageDraft(.init(uuid: UUID())))
        let entered = AsyncStream<Void>.makeStream()
        let cancelled = AsyncStream<Void>.makeStream()
        let transport = LateAttachmentUpload(entered: entered.continuation, cancelled: cancelled.continuation, originals: stager)
        let uploader = ForegroundConversationAttachmentUploader(durable: transport)
        let request = Task { try await uploader.upload(attachment) }
        var starts = entered.stream.makeAsyncIterator()
        _ = await starts.next()
        if cancelCaller { request.cancel() }
        let close = Task {
            await uploader.close()
            try await fixture.close()
        }
        var cancellations = cancelled.stream.makeAsyncIterator()
        _ = await cancellations.next()
        #expect(try await fixture.resources.storageSnapshot().files.count == 1)
        await transport.release()
        try await close.value
        await #expect(throws: CancellationError.self) { try await request.value }
        await #expect(throws: CancellationError.self) { try await uploader.upload(attachment) }
        #expect(await transport.calls == ["user-avatar"])
        #expect(FileManager.default.fileExists(atPath: fixture.scope.resourceFilesDirectory.path))
        #expect(FileManager.default.fileExists(atPath: source.path))
        await uploader.close()
        entered.continuation.finish()
        cancelled.continuation.finish()
    }
}

private actor LateAttachmentUpload: DurableConversationSending {
    let entered: AsyncStream<Void>.Continuation
    let cancelled: AsyncStream<Void>.Continuation
    let originals: FileConversationAttachmentStager
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var calls: [String] = []
    init(entered: AsyncStream<Void>.Continuation, cancelled: AsyncStream<Void>.Continuation, originals: FileConversationAttachmentStager) {
        self.entered = entered; self.originals = originals
        self.cancelled = cancelled
    }
    func upload(_ attachment: StagedConversationAttachment, usage: ResourceUsage) async throws -> MediaReference {
        #expect(usage == .userAvatar)
        let lease = try await originals.borrow(.selection(attachment.localAssetID))
        calls.append("user-avatar")
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                continuation = $0
                entered.yield(())
            }
        } onCancel: { cancelled.yield(()) }
        // Model a transfer that keeps reading the file after cancellation.
        #expect(try Data(contentsOf: lease.fileURL) == Data([1]))
        await lease.release()
        return .init(mediaID: .init(uuid: UUID()))
    }
    func freezeSend(text: String, mentions: [MentionTarget], replyTo: MessageReplyReference?, roomID: RoomID,
                    attachments: [StagedConversationAttachment]) throws { throw CancellationError() }
    func copyAttachments(sources: [ResourceImportSource], to room: RoomID) throws { throw CancellationError() }
    func pending(in roomID: RoomID) -> [DurableConversationSendService.Pending] { [] }
    nonisolated func pendingPageUpdates(in roomID:RoomID,page:Int) -> AsyncThrowingStream<DurableConversationSendService.PendingPage,any Error> {
        AsyncThrowingStream { $0.yield(.init(items:[],hasNext:false));$0.finish() }
    }
    func retry(intentID: UUID) throws { throw CancellationError() }
    func cancel(intentID: UUID) throws { throw CancellationError() }
    func runRecovery() async throws {}
    func close() {}
    func release() { continuation?.resume(); continuation = nil }
}
