import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

struct ResourceCapabilitiesTests {
    @Test("freezing a real attachment and its original dependency never waits for a capability or transport request")
    func freezesOfflineOriginalWithoutNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "offline-original-freeze-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: root.appending(path: "IM.sqlite"),
            installationBinding: .init(value: UUID()), userID: account)
        let resources = try await makeResourceTestCenter(store: store, root: root)
        let source = root.appending(path: "offline.txt"); try Data("offline original".utf8).write(to: source)
        let asset = try await resources.importLocal(at: source, displayName: .init("offline.txt"), contentType: .init("text/plain"), purpose: .messageDraft(room))
        let reader = OfflineCapabilityReader()
        let engine = ResourceTransferEngine(store: store, control: NoFreezeTransport(), executor: NoFreezeTransport(),
            resources: resources, capabilities: .init(reader: reader))
        let jobID = UUID()
        let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
            usage: .messageAttachment(room), contentType: asset.contentType.value, byteCount: asset.byteCount,
            checksum: asset.checksum, displayName: asset.displayName)
        let intent = try SendIntent(id: UUID(), roomID: room, clientMessageID: .init(uuid: UUID()), text: "offline draft", attachmentJobIDs: [jobID])
        try await engine.prepareSend(intent, resources: [.init(id: jobID, request: request, localAssetID: asset.id)])
        #expect(await reader.reads == 0)
        #expect(try await store.preparingSendIntent(id: intent.id)?.clientMessageID == intent.clientMessageID)
        #expect(try await store.resourceTransfer(id: jobID)?.stage == .prepared)
        #expect(try await resources.selectedLocalAssets(purpose: .messageDraft(room)).isEmpty)
        let lease = try await resources.borrowLocalOriginal(for: .upload(jobID))
        #expect(try Data(contentsOf: lease.fileURL) == Data("offline original".utf8))
        await lease.release()
        await engine.close(); await resources.close(); try await store.close()
    }

    @Test func readsAuthenticatedBoundedCapabilityEndpoint() async throws {
        let endpoint=try #require(URL(string:"https://account.invalid/api/resource-uploads"))
        let expected=try ResourceCapabilities(uploadModes:[.httpPut],maximumBytes:4096,allowedUsages:[.messageAttachment],maximumParts:0,backgroundTransfer:false)
        let transport=CapabilityHTTPTransport(body:try JSONEncoder().encode(expected))
        let client=try HTTPResourceUploadClient(endpoint:endpoint,credentials:CapabilityCredentials(),transport:transport)
        #expect(try await client.capabilities()==expected)
        let request=try #require(await transport.request)
        #expect(request.url?.path=="/api/resource-capabilities")
        #expect(request.httpMethod=="GET" && request.httpBody==nil)
        #expect(request.value(forHTTPHeaderField:"Authorization")=="Bearer account-only")
        #expect(request.value(forHTTPHeaderField:"Cache-Control")=="no-store")
        #expect(request.timeoutInterval==5)
    }

    @Test func offlineCapabilityReadKeepsDraftAdmissionOpenAndBacksOff() async throws {
        let reader=OfflineCapabilityReader()
        let cache=ResourceCapabilitiesCache(reader:reader)
        try await cache.refreshIfNeeded()
        try await cache.refreshIfNeeded()
        #expect(await reader.reads==1)
        let request=try ResourceUploadRequest(operationID:.init(UUID().uuidString),mediaID:.init(UUID().uuidString),usage:.userAvatar,contentType:"image/png",byteCount:100,checksum:.init(value:String(repeating:"a",count:64)))
        try await cache.validateNewUpload(request)
        await cache.close()
        await #expect(throws:CancellationError.self) { try await cache.validateNewUpload(request) }
    }

    @Test func imageInputLimitPreservesTheLargerNonImageBudget() async throws {
        let capability = try ResourceCapabilities(uploadModes: [.httpPut], maximumBytes: 4096,
            allowedUsages: [.messageAttachment], maximumParts: 0, backgroundTransfer: false,
            maximumImageBytes: 2048)
        #expect(try JSONDecoder().decode(ResourceCapabilities.self, from: JSONEncoder().encode(capability)) == capability)
        let cache = ResourceCapabilitiesCache(reader: FixedCapabilityReader(value: capability))
        try await cache.refreshIfNeeded()
        func request(_ contentType: String) throws -> ResourceUploadRequest {
            try .init(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
                usage: .messageAttachment(.init(uuid: UUID())), contentType: contentType,
                byteCount: 2049, checksum: .init(value: String(repeating: "a", count: 64)))
        }
        await #expect(throws: ResourceCapabilityError.fileTooLarge(maximumBytes: 2048)) {
            try await cache.validateNewUpload(request("image/png"))
        }
        try await cache.validateNewUpload(request("application/octet-stream"))
    }
}

private struct NoFreezeTransport: ResourceUploadControlling, ResourcePlanExecuting {
    func create(_ request: ResourceUploadRequest) throws -> ResourceUploadSession { Issue.record("freeze issued create"); throw CancellationError() }
    func status(_ locator: ResourceUploadLocator) throws -> ResourceUploadSession { Issue.record("freeze issued status"); throw CancellationError() }
    func target(_ session: ResourceUploadSession) throws -> ResourceTransferPlan? { Issue.record("freeze issued target"); throw CancellationError() }
    func finalize(_ session: ResourceUploadSession) throws -> ResourceUploadSession { Issue.record("freeze issued finalize"); throw CancellationError() }
    func cancel(_ session: ResourceUploadSession) throws -> ResourceUploadSession { Issue.record("freeze issued cancel"); throw CancellationError() }
    func upload(fileURL: URL, plan: ResourceTransferPlan) throws { Issue.record("freeze issued byte upload"); throw CancellationError() }
}

private struct FixedCapabilityReader: ResourceCapabilityReading {
    let value: ResourceCapabilities
    func capabilities() async throws -> ResourceCapabilities { value }
}

private actor OfflineCapabilityReader:ResourceCapabilityReading {
    var reads=0
    func capabilities() throws -> ResourceCapabilities { reads += 1;throw URLError(.notConnectedToInternet) }
}
private struct CapabilityCredentials:ClientMediaEdgeCredentialProvider {
    func mediaEdgeCredentials() throws -> ClientMediaEdgeCredentials {
        .init(accessToken:"account-only",deviceID:try .init("00000000-0000-0000-0000-000000000001"))
    }
}
private actor CapabilityHTTPTransport:ClientMediaEdgeHTTPTransport {
    let body:Data
    var request:URLRequest?
    init(body:Data) {self.body=body}
    func data(for request:URLRequest) throws -> (Data,HTTPURLResponse) {
        self.request=request
        let url=try #require(request.url)
        return (body,try #require(HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])))
    }
}
