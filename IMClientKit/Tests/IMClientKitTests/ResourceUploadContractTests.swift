import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
import IMCore
import Testing
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

@Suite("Upload response context and durable session binding", .timeLimit(.minutes(1)))
struct ResourceUploadContractTests {
    enum Usage: CaseIterable, Sendable { case attachment, personalAvatar, groupAvatar }
    enum Action: String, CaseIterable, Sendable { case create, status, finalize, cancel }
    enum Mutation: CaseIterable, Sendable { case session, media, generation }
    enum HomeMismatch: CaseIterable, Sendable { case otherScope, wrongKind }
    enum LocatorMismatch: CaseIterable, Sendable { case home, session }

    @Test(arguments: ["supply", "stored", "completed", "invalidConfirmation"])
    func previewNegotiationOnlySuppliesBytesWhenRequested(_ route: String) async throws {
        let f = try Fixture(previews: true)
        let result = try f.session(ready: route == "completed")
        let response: ResourcePreviewTargets = route == "stored" ? .stored : .supply
        let confirmation: ResourcePreviewTargets = route == "invalidConfirmation" ? .supply : .stored
        let http = try UploadContractHTTP(data: JSONEncoder().encode(result), subsequent: [
            JSONEncoder().encode(response), JSONEncoder().encode(confirmation)
        ])
        let client = try f.client(http)
        if route == "invalidConfirmation" {
            await #expect(throws: ClientMediaTransferError.invalidMediaEdgeResponse) {
                try await client.create(f.request)
            }
        } else {
            #expect(try await client.create(f.request) == result)
        }
        let sent = await http.sent
        #expect(sent.count == (route == "completed" ? 1 : route == "stored" ? 2 : 3))
        let declaration = try #require(sent.first?.httpBody)
        #expect(try JSONDecoder().decode(ResourceUploadRequest.self, from: declaration) == f.request.uploadDeclaration())
        #expect(!String(decoding: declaration, as: UTF8.self).contains("clientPreviews"))
        for (index, request) in sent.dropFirst().enumerated() {
            #expect(request.url?.path == "/api/resource-uploads/previews")
            #expect(request.httpMethod == "POST")
            let submission = try JSONDecoder().decode(ResourcePreviewSubmission.self, from: #require(request.httpBody))
            #expect(submission.locator == result.locator)
            #expect(submission.generation == result.generation)
            #expect(submission.previews == (index == 0 ? nil : f.request.clientPreviews))
        }
    }

    @Test(arguments: ["direct", "replay", "token", "header", "checksum", "size", "method", "expired", "denied"])
    func previewPUTBindsBothPartsBeforeSendingAndIsolatesAccountCredentials(_ mode: String) async throws {
        let f = try Fixture(previews: true), result = try f.session()
        let manifest = try #require(f.request.previewManifest)
        let thumbnail = try ResourceTransferPlan(mode: .httpPut, url: #require(URL(string: "https://oss.invalid/thumb/\(mode)")),
            expiresAt: .distantFuture, expectedByteCount: manifest.thumbnail.byteCount, checksum: manifest.thumbnail.checksum)
        let headers: [ResourceTransferHeader] = mode == "header" ? [try .init(name: "X-IM-Device-ID", value: "leak")] : []
        let poster = try ResourceTransferPlan(mode: mode == "method" ? .httpGet : .httpPut,
            url: #require(URL(string: "https://oss.invalid/poster/\(mode)" + (mode == "token" ? "?key=f%69xture" : ""))),
            headers: headers, expiresAt: mode == "expired" ? .distantPast : .distantFuture,
            expectedByteCount: manifest.poster.byteCount + (mode == "size" ? 1 : 0),
            checksum: mode == "checksum" ? manifest.thumbnail.checksum : manifest.poster.checksum)
        let plans = ResourcePreviewTargets.direct(thumbnail: thumbnail, poster: poster)
        let http = try UploadContractHTTP(data: JSONEncoder().encode(result), subsequent: [JSONEncoder().encode(plans)])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PreviewObjectProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let diagnostics = NetworkDiagnostics()
        let client = try f.client(http, executor: .init(session: session, diagnostics: diagnostics))
        switch mode {
        case "direct", "replay":
            #expect(try await client.create(f.request) == result)
            #expect(diagnostics.snapshot().resources.count == 2)
        case "denied":
            await #expect(throws: HTTPFailure.self) { try await client.create(f.request) }
            #expect(diagnostics.snapshot().resources.count == 1)
        default:
            let expected: ClientMediaTransferError = mode == "expired" ? .targetExpired : .invalidTarget
            await #expect(throws: expected) { try await client.create(f.request) }
            #expect(diagnostics.snapshot().resources.isEmpty)
        }
        let sent = await http.sent
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { !String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains("JPEG") })
    }

    @Test func cancelWithoutASavedSessionNeverUploadsPreviews() async throws {
        let f = try await StoreFixture(usage: .attachment, previews: true)
        let http = try UploadContractHTTP(data: JSONEncoder().encode(f.context.session()),
            subsequent: [JSONEncoder().encode(f.context.session(cancelled: true))])
        let engine = try ResourceTransferEngine(store: f.store, control: f.context.client(http),
                                                executor: URLSessionResourcePlanExecutor(), resources: f.center)
        try await engine.cancel(id: f.job)
        #expect(try await engine.resume(id: f.job).stage == .cancelled)
        let sent = await http.sent
        #expect(sent.map { $0.url?.path } == ["/api/resource-uploads", "/api/resource-uploads/cancel"])
        #expect(try JSONDecoder().decode(ResourceUploadRequest.self, from: #require(sent.first?.httpBody)) == f.context.request.uploadDeclaration())
        await engine.close()
        try await f.close()
    }

    @Test(arguments: Action.allCases)
    func matchingResponsePreservesAdvancedGenerationAndCompletion(action: Action) async throws {
        let f = try Fixture(), result = try f.session(generation: 3, ready: true)
        let http = UploadContractHTTP(data: try JSONEncoder().encode(result)), client = try f.client(http)
        #expect(try await f.perform(action, client: client) == result)
        let request = try #require(await http.last), body = try #require(request.httpBody)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(request.url?.path == "/api/resource-uploads" + (action == .create ? "" : "/" + action.rawValue))
        switch action {
        case .create: #expect(try JSONDecoder().decode(ResourceUploadRequest.self, from: body) == f.request)
        case .status: #expect(try JSONDecoder().decode(ResourceUploadLocator.self, from: body) == f.locator)
        case .finalize:
            let input = try JSONDecoder().decode(ResourceUploadFinalizeRequest.self, from: body)
            #expect(input.locator == f.locator && input.generation == 2)
        case .cancel:
            let input = try JSONDecoder().decode(ResourceUploadCancelRequest.self, from: body)
            #expect(input.locator == f.locator && input.generation == 2)
        }
    }

    @Test(arguments: Usage.allCases)
    func creationRequiresMatchingMediaAndTargetScope(usage: Usage) async throws {
        let f = try Fixture(usage: usage), valid = try f.session()
        #expect(try await f.client(UploadContractHTTP(data: JSONEncoder().encode(valid))).create(f.request) == valid)
        var mismatches = [try f.session(media: .init(uuid: UUID())), try f.session(home: f.wrongHome(.wrongKind))]
        if usage != .personalAvatar { mismatches.append(try f.session(home: f.wrongHome(.otherScope))) }
        for wrong in mismatches {
            let client = try f.client(UploadContractHTTP(data: JSONEncoder().encode(wrong)))
            await #expect(throws: ClientMediaTransferError.invalidMediaEdgeResponse) { try await client.create(f.request) }
        }
    }

    @Test(arguments: LocatorMismatch.allCases)
    func statusRequiresTheRequestedLocator(mismatch: LocatorMismatch) async throws {
        let f = try Fixture()
        let wrong = try f.session(home: mismatch == .home ? f.wrongHome(.otherScope) : nil,
            sessionID: mismatch == .session ? .init(uuid: UUID()) : nil)
        let client = try f.client(UploadContractHTTP(data: JSONEncoder().encode(wrong)))
        await #expect(throws: ClientMediaTransferError.invalidMediaEdgeResponse) { try await client.status(f.locator) }
    }

    @Test(arguments: [Action.finalize, .cancel], Mutation.allCases)
    func mutationResponsesCannotSwitchIdentityOrRegressGeneration(action: Action, mutation: Mutation) async throws {
        let f = try Fixture()
        let wrong = try f.session(sessionID: mutation == .session ? .init(uuid: UUID()) : nil,
            media: mutation == .media ? .init(uuid: UUID()) : nil, generation: mutation == .generation ? 1 : 3)
        let client = try f.client(UploadContractHTTP(data: JSONEncoder().encode(wrong)))
        await #expect(throws: ClientMediaTransferError.invalidMediaEdgeResponse) { try await f.perform(action, client: client) }
    }

    @Test(arguments: Usage.allCases, HomeMismatch.allCases)
    func firstSessionRequiresTheBoundDestinationAccountOrRoom(usage: Usage, mismatch: HomeMismatch) async throws {
        let f = try await StoreFixture(usage: usage)
        await #expect(throws: ResourceJournalError.conflict) {
            try await f.store.saveResourceSession(f.context.session(home: f.context.wrongHome(mismatch)), for: f.job)
        }
        let stored = try #require(try await f.store.resourceTransfer(id: f.job))
        #expect(stored.session == nil && stored.stage == .prepared)
        guard stored.session == nil else { try await f.close(); return }
        let valid = try f.context.session()
        try await f.store.saveResourceSession(valid, for: f.job)
        #expect(try await f.store.resourceTransfer(id: f.job)?.session == valid)
        try await f.close()
    }

    @Test(arguments: Mutation.allCases)
    func cancellationConfirmationCannotReplaceKnownSessionIdentity(mutation: Mutation) async throws {
        let f = try await StoreFixture(usage: .attachment), valid = try f.context.session()
        try await f.store.saveResourceSession(valid, for: f.job)
        _ = try #require(try await f.store.requestResourceCancellation(id: f.job))
        let before = try #require(try await f.store.resourceTransfer(id: f.job))
        let wrong = try f.context.session(sessionID: mutation == .session ? .init(uuid: UUID()) : nil,
            media: mutation == .media ? .init(uuid: UUID()) : nil, generation: mutation == .generation ? 1 : 3,
            cancelled: true)
        await #expect(throws: ResourceJournalError.conflict) {
            try await f.store.confirmResourceCancellation(id: f.job, session: wrong)
        }
        let after = try #require(try await f.store.resourceTransfer(id: f.job))
        #expect(after.session == before.session && after.stage == before.stage && after.cancellationRequested)
        guard after.session == before.session else { try await f.close(); return }
        let cancelled = try f.context.session(generation: 3, cancelled: true)
        try await f.store.confirmResourceCancellation(id: f.job, session: cancelled)
        #expect(try await f.store.resourceTransfer(id: f.job)?.stage == .cancelled)
        try await f.close()
    }

    private struct Fixture {
        static let bytes = Data(repeating: UInt8(7), count: 42)
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let request: ResourceUploadRequest
        let locator: ResourceUploadLocator
        init(usage: Usage = .attachment, previews: Bool = false) throws {
            let target: ResourceUsage = switch usage {
            case .attachment: .messageAttachment(room)
            case .personalAvatar: .userAvatar
            case .groupAvatar: .groupAvatar(room)
            }
            let variants: ResourceClientPreviews? = if previews {
                try ResourceClientPreviews(
                    thumbnailJPEG: #require(Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAAQAAkBAREA/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAA/AKAD/9k=")),
                    posterJPEG: #require(Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAAgABIBAREA/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAA/AKAAAAP/2Q==")))
            } else { nil }
            request = try .init(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()), usage: target,
                contentType: "image/png", byteCount: Int64(Self.bytes.count),
                checksum: .init(value: SHA256.hash(data: Self.bytes).map { String(format: "%02x", $0) }.joined()), displayName: .init("upload.png"),
                clientImageDimensions: variants?.posterDimensions, clientPreviews: variants)
            locator = .init(home: target.home(actorUserID: user), sessionID: .init(uuid: UUID()))
        }
        func wrongHome(_ mismatch: HomeMismatch) -> ResourceHome {
            switch (locator.home, mismatch) {
            case (.account, .otherScope): .account(.init(uuid: UUID()))
            case (.account, .wrongKind): .room(room)
            case (.room, .otherScope): .room(.init(uuid: UUID()))
            case (.room, .wrongKind): .account(user)
            }
        }
        func session(home: ResourceHome? = nil, sessionID: MediaUploadSessionID? = nil, media: MediaID? = nil,
                     generation: Int64 = 2, ready: Bool = false, cancelled: Bool = false) throws -> ResourceUploadSession {
            try .init(locator: .init(home: home ?? locator.home, sessionID: sessionID ?? locator.sessionID),
                mediaID: media ?? request.mediaID, generation: generation,
                state: cancelled ? .cancelled : ready ? .completed : .created, resourceState: ready ? .ready : .pending,
                expiresAt: .distantFuture, bindableUntil: ready ? .distantFuture : nil)
        }
        func client(_ http: UploadContractHTTP, executor: URLSessionResourcePlanExecutor = .init()) throws -> HTTPResourceUploadClient {
            try .init(endpoint: #require(URL(string: "https://account.invalid/api/resource-uploads")),
                credentials: UploadContractCredentials(), transport: http, previewExecutor: executor)
        }
        func perform(_ action: Action, client: HTTPResourceUploadClient) async throws -> ResourceUploadSession {
            switch action {
            case .create: try await client.create(request)
            case .status: try await client.status(locator)
            case .finalize: try await client.finalize(session())
            case .cancel: try await client.cancel(session())
            }
        }
    }
    private struct StoreFixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "upload-contract-\(UUID())")
        let job = UUID()
        let context: Fixture
        let store: GRDBLocalSyncStore
        let center: ResourceCenter
        init(usage: Usage, previews: Bool = false) async throws {
            context = try Fixture(usage: usage, previews: previews)
            store = try .init(databaseURL: root.appending(path: "IM.sqlite"), installationBinding: .init(value: UUID()), userID: context.user)
            center = try await makeResourceTestCenter(store: store, root: root)
            let purpose: LocalResourceAssetPurpose = switch context.request.usage {
            case .messageAttachment(let room): .messageDraft(room)
            case .groupAvatar(let room): .groupAvatar(room)
            case .userAvatar: .personalAvatar
            }
            let asset = try await center.importLocal(data: Fixture.bytes, displayName: context.request.displayName,
                contentType: .init(context.request.contentType), purpose: purpose,
                imageDimensions: context.request.clientImageDimensions, previews: context.request.clientPreviews)
            _ = try await store.prepareResourceTransfer(id: job, request: context.request, localAssetID: asset.id)
        }
        func close() async throws { await center.close(); try await store.close(); try FileManager.default.removeItem(at: root) }
    }
}
private struct UploadContractCredentials: ClientMediaEdgeCredentialProvider {
    func mediaEdgeCredentials() -> ClientMediaEdgeCredentials { .init(accessToken: "fixture", deviceID: .init(uuid: UUID())) }
}
private actor UploadContractHTTP: ClientMediaEdgeHTTPTransport {
    var responses: [Data]
    var sent: [URLRequest] = []
    var last: URLRequest? { sent.last }
    init(data: Data, subsequent: [Data] = []) { responses = [data] + subsequent }
    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        sent.append(request)
        guard !responses.isEmpty else { throw ClientMediaTransferError.invalidMediaEdgeResponse }
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]))
        return (responses.removeFirst(), response)
    }
}

private final class PreviewObjectProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        #expect(url.host == "oss.invalid" && request.httpMethod == "PUT")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "X-IM-Device-ID") == nil)
        let status = switch url.lastPathComponent {
        case "replay": url.path.contains("thumb") ? 409 : 412
        case "denied": 403
        default: 200
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
