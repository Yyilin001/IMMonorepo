import AsyncHTTPClient
import Crypto
import Foundation
import IMCore
import IMServerApplication
import Testing
@testable import IMServerInfrastructure

struct OSSNativeCopyTests {
    @Test(arguments: [false, true])
    func publishVerifiesOnceThenUsesConditionalProviderCopy(multipart: Bool) async throws {
        let fixture = try await CopyFixture(multipart: multipart)
        let result = try await fixture.publish()
        #expect(result == fixture.expected)
        let trace = await fixture.origin.trace
        #expect(trace.readBytes == fixture.content.count)
        #expect(trace.copiedKeys == fixture.sourceKeys)
        #expect(trace.completions == (multipart ? 1 : 0))
        #expect(trace.aborts == 0)
        #expect(await fixture.origin.bytes(at: fixture.destination) == fixture.content)
    }

    @Test(arguments: [false, true])
    func corruptStagingDataIsRejectedBeforeAnyPublishRequest(multipart: Bool) async throws {
        let fixture = try await CopyFixture(multipart: multipart, fault: .badRead)
        await #expect(throws: ResourceProviderError.integrityMismatch) { try await fixture.publish() }
        let trace = await fixture.origin.trace
        #expect(trace.writeMethods.isEmpty)
        #expect(await fixture.origin.bytes(at: fixture.destination) == nil)
    }

    @Test(arguments: [false, true])
    func stagingVersionChangeCannotPublishTheReplacement(multipart: Bool) async throws {
        let fixture = try await CopyFixture(multipart: multipart, fault: .versionChanged)
        await #expect(throws: ResourceProviderError.preconditionFailed) { try await fixture.publish() }
        let trace = await fixture.origin.trace
        #expect(trace.readBytes == fixture.content.count)
        #expect(trace.completions == 0)
        #expect(trace.aborts == (multipart ? 1 : 0))
        #expect(await fixture.origin.bytes(at: fixture.destination) == nil)
    }

    @Test(arguments: [false, true])
    func errorDocumentInASuccessfulCopyResponseIsNotAReceipt(multipart: Bool) async throws {
        let fixture = try await CopyFixture(multipart: multipart, fault: .embeddedError)
        await #expect(throws: ResourceProviderError.operationOutcomeUnknown) { try await fixture.publish() }
        let trace = await fixture.origin.trace
        #expect(trace.completions == 0)
        #expect(trace.aborts == (multipart ? 1 : 0))
    }

    @Test func forwardingCopiesWithoutAnyGETAndReplaysOnlyTheExactDestination() async throws {
        let fixture = try await CopyFixture(multipart: false)
        let storage = fixture.storage
        let source = fixture.expected
        await fixture.origin.insert(fixture.content, key: fixture.destination)
        let destination = try storage.allocate()
        let copied = try await storage.copy(source, to: destination)
        #expect(copied.reference == destination)
        #expect(copied.sha256 == source.sha256)
        #expect(try await storage.copy(source, to: destination) == copied)
        let conflicting = try storage.allocate()
        let other = Data(repeating: 1, count: fixture.content.count)
        let conflictKey = try storage.key(conflicting)
        await fixture.origin.insert(other, key: conflictKey)
        await #expect(throws: ResourceProviderError.integrityMismatch) { try await storage.copy(source, to: conflicting) }
        #expect(await fixture.origin.bytes(at: conflictKey) == other)
        let trace = await fixture.origin.trace
        #expect(trace.readBytes == 0)
        #expect(trace.writeMethods == ["PUT", "PUT", "PUT"])
        #expect(trace.copiedKeys == [fixture.destination])
    }

    @Test func previewPlanSignsJPEGContentLengthAndDigestForEachRendition() async throws {
        let origin = NativeCopyOrigin(fault: nil)
        let configuration = try originConfiguration()
        let client = origin.client(configuration)
        let signer = try await client.signer()
        let storage = OSSObjectStorage(client: client)
        let manifest = try ResourcePreviewManifest(reviewJPEGPreviews())
        let expires = Date().addingTimeInterval(120)
        for part in [manifest.thumbnail, manifest.poster] {
            let reference = try storage.allocate()
            let plan = try await storage.previewPlan(reference, part: part, expiresAt: expires)
            #expect(plan.mode == .httpPut)
            #expect(plan.expectedByteCount == part.byteCount)
            #expect(plan.checksum == part.checksum)
            var headers = Dictionary(uniqueKeysWithValues: plan.headers.map { ($0.name, $0.value) })
            #expect(headers["x-oss-meta-im-sha256"] == part.checksum.value)
            #expect(headers["content-type"] == "image/jpeg")
            #expect(headers["x-oss-object-acl"] == "private")
            #expect(headers["x-oss-forbid-overwrite"] == "true")
            let query = try #require(URLComponents(url: plan.url, resolvingAgainstBaseURL: false)?.queryItems)
            let duration = try #require(query.first { $0.name == "x-oss-expires" }?.value.flatMap(Double.init))
            let issued = Date(timeIntervalSince1970: floor(expires.timeIntervalSince1970) - duration)
            headers["content-length"] = String(part.byteCount)
            func signedURL(_ values: [String: String]) throws -> URL {
                try signer.presignedURL(endpoint: configuration.clientEndpoint, method: "PUT",
                    key: storage.key(reference), headers: values, additionalHeaders: ["content-length"],
                    now: issued, expiresAt: expires)
            }
            #expect(try signedURL(headers) == plan.url)
            headers.removeValue(forKey: "x-oss-meta-im-sha256")
            #expect(try signedURL(headers) != plan.url)
        }
        #expect(await origin.trace.writeMethods.isEmpty)
    }
}

private struct CopyFixture: Sendable {
    let origin: NativeCopyOrigin
    let storage: OSSObjectStorage
    let upload: OSSUploadTransport
    let media = MediaID(uuid: UUID())
    let content: Data
    let sourceKeys: [String]
    let destination: String
    let expected: StoredObjectFacts
    let parts: [ResourceUploadPart]

    init(multipart: Bool, fault: NativeCopyOrigin.Fault? = nil) async throws {
        origin = NativeCopyOrigin(fault: fault)
        let client = origin.client(try originConfiguration())
        storage = OSSObjectStorage(client: client)
        upload = OSSUploadTransport(client: client)
        let first = Data(repeating: 42, count: multipart ? 8 * 1_024 * 1_024 : 1_048_577)
        let last = Data([9, 8, 7])
        content = multipart ? first + last : first
        let checksum = try ossMultipartChecksum(content)
        let reference = try storage.allocate()
        destination = try storage.key(reference)
        expected = try .init(reference: reference, byteCount: Int64(content.count), sha256: Data(SHA256.hash(data: content)))
        if multipart {
            let one = upload.partKey(mediaID: media, checksum: checksum, number: 1)
            let two = upload.partKey(mediaID: media, checksum: checksum, number: 2)
            sourceKeys = [one, two]
            await origin.insert(first, key: one)
            await origin.insert(last, key: two)
            parts = try await upload.confirmedParts(mediaID: media, byteCount: expected.byteCount, checksum: checksum)
        } else {
            sourceKeys = [upload.key(media)]
            await origin.insert(content, key: sourceKeys[0])
            parts = []
        }
    }

    func publish() async throws -> StoredObjectFacts {
        try await upload.publish(mediaID: media, parts: parts, expected: expected)
    }
}

/// In-memory provider at the signed HTTP boundary. Only verification GETs may carry bytes.
/// PUTs must be provider copy instructions, never local uploads of the object body.
private actor NativeCopyOrigin {
    enum Fault { case badRead, versionChanged, embeddedError }
    struct Trace: Sendable {
        var readBytes = 0
        var copiedKeys: [String] = []
        var writeMethods: [String] = []
        var completions = 0
        var aborts = 0
    }
    private struct Object {
        let data: Data
        let etag = "\"" + UUID().uuidString + "\""
        var digest: String { OSSSigner.hex(Data(SHA256.hash(data: data))) }
    }
    private let fault: Fault?
    private let uploadID = "opaque+upload/42="
    private var objects: [String: Object] = [:]
    private var composing: (destination: String, digest: String, content: Data)?
    private(set) var trace = Trace()

    init(fault: Fault?) { self.fault = fault }
    func insert(_ bytes: Data, key: String) { objects[key] = Object(data: bytes) }
    func bytes(at key: String) -> Data? { objects[key]?.data }

    nonisolated func client(_ configuration: OSSConfiguration) -> OSSClient {
        OSSClient(configuration: configuration,
            credentials: .init(load: { .init(accessKeyID: "fixture", accessKeySecret: "fixture-secret") }),
            execute: { request, maximum in
                if let body = request.body {
                    for try await buffer in body { #expect(buffer.readableBytes == 0) }
                }
                return try await self.respond(request, maximum: maximum, bucket: configuration.bucket)
            })
    }

    private func respond(_ request: HTTPClientRequest, maximum: Int, bucket: String) throws -> OSSResponse {
        let url = try #require(URLComponents(string: request.url))
        let key = String(url.path.dropFirst())
        let query = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let method = request.method.rawValue
        func header(_ name: String) -> String? { request.headers.first(name: name) }
        func reply(_ code: Int, _ xml: String = "") -> OSSResponse {
            .init(status: code, headers: [:], body: Data(xml.utf8))
        }
        #expect(header("authorization")?.hasPrefix("OSS4-HMAC-SHA256") == true)
        if method == "HEAD" || method == "GET" {
            guard let object = objects[key] else { return reply(404) }
            if method == "HEAD" {
                return .init(status: 200, headers: ["content-length": String(object.data.count), "etag": object.etag,
                    "x-oss-meta-im-sha256": object.digest], body: Data())
            }
            #expect(header("if-match") == object.etag)
            let range = try #require(header("range"))
            let bounds = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            guard bounds.count == 2, bounds[0] >= 0, bounds[0] <= bounds[1], bounds[1] < object.data.count else {
                return reply(416)
            }
            var bytes = object.data.subdata(in: bounds[0]..<(bounds[1] + 1))
            #expect(bytes.count <= maximum)
            trace.readBytes += bytes.count
            if fault == .badRead { bytes[0] ^= 1 }
            return .init(status: 206, headers: ["etag": object.etag,
                "content-range": "bytes \(bounds[0])-\(bounds[1])/\(object.data.count)"], body: bytes)
        }
        trace.writeMethods.append(method)
        if method == "POST", query["uploads"] != nil {
            #expect(header("x-oss-forbid-overwrite") == "true")
            #expect(header("x-oss-object-acl") == "private")
            composing = (key, try #require(header("x-oss-meta-im-sha256")), Data())
            return reply(200, "<InitiateMultipartUploadResult><UploadId>\(uploadID)</UploadId></InitiateMultipartUploadResult>")
        }
        if method == "PUT" {
            let source = try #require(header("x-oss-copy-source"))
            let prefix = "/" + bucket + "/"
            #expect(source.hasPrefix(prefix))
            let sourceKey = String(source.dropFirst(prefix.count))
            let object = try #require(objects[sourceKey])
            #expect(header("x-oss-copy-source-if-match") == object.etag)
            if fault == .versionChanged || objects[key] != nil { return reply(412) }
            if fault == .embeddedError { return reply(200, "<Error><Code>InternalError</Code></Error>") }
            trace.copiedKeys.append(sourceKey)
            if query["uploadId"] != nil {
                #expect(query["uploadId"] == uploadID)
                #expect(query["partNumber"] == String(trace.copiedKeys.count))
                #expect(composing?.destination == key)
                composing?.content.append(object.data)
                return reply(200, "<CopyPartResult/>")
            }
            #expect(header("x-oss-forbid-overwrite") == "true")
            #expect(header("x-oss-object-acl") == "private")
            #expect(header("x-oss-metadata-directive") == "REPLACE")
            #expect(header("x-oss-meta-im-sha256") == object.digest)
            insert(object.data, key: key)
            return reply(200, "<CopyObjectResult/>")
        }
        let session = try #require(composing)
        #expect(session.destination == key)
        #expect(query["uploadId"] == uploadID)
        composing = nil
        if method == "DELETE" {
            trace.aborts += 1
            return reply(204)
        }
        #expect(method == "POST")
        #expect(header("x-oss-complete-all") == "yes")
        #expect(header("x-oss-forbid-overwrite") == "true")
        insert(session.content, key: key)
        #expect(objects[key]?.digest == session.digest)
        trace.completions += 1
        return reply(200, "<CompleteMultipartUploadResult/>")
    }
}
