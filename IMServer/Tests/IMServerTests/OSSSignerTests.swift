import Foundation
import Testing
import IMCore
import IMServerApplication
@testable import IMServerInfrastructure

struct OSSSignerTests {
    @Test func wholeBackgroundUploadUsesOneSignedPutAndExactGrant() async throws {
        let configuration = try OSSConfiguration(bucket: "test-bucket", region: "cn-shenzhen",
            endpoint: #require(URL(string: "https://test-bucket.oss-cn-shenzhen.aliyuncs.com")),
            prefix: "validation/", binding: .init(id: "test-oss", configurationRevision: 1))
        let client = OSSClient(configuration: configuration,
            credentials: .init(load: { .init(accessKeyID: "test-ak", accessKeySecret: "test-sk", securityToken: nil) }))
        do {
            let transport = OSSUploadTransport(client: client), media = MediaID(uuid: UUID())
            let storage = OSSObjectStorage(client: client)
            let registry = try ResourceStorageRegistry(storages: [storage], defaultBinding: configuration.binding)
            let downloadStorage = try storage.allocate()
            let delivery = try SignedResourceDelivery(registry: registry, baseURL: URL(string: "https://edge.example")!,
                keyID: "test", keys: ["test": Data(repeating: 1, count: 32)])
            let direct = try await delivery.issue(.init(facts: .init(reference: downloadStorage, byteCount: 42,
                sha256: Data(repeating: 7, count: 32)), expiresAt: Date().addingTimeInterval(60)))
            #expect(direct.url.host == configuration.endpoint.host)
            #expect(direct.url.path == "/" + (try storage.key(downloadStorage)))
            #expect(direct.url.query?.contains("x-oss-signature=") == true)
            #expect(direct.expectedByteCount == 42 && direct.mode == .httpGet)
            let hash = try ResourceChecksum(sha256WireBytes: Data(repeating: 7, count: 32))
            let manifest = try ResourceBlockManifest(byteCount: 42, checksum: hash, blockChecksums: [hash])
            let range = try ResourceReadRange(byteRange: .init(lowerBound: 0, upperBound: 41), requestGeneration: UUID(),
                manifestDigest: manifest.digest, actor: .init(uuid: UUID()), device: .init(uuid: UUID()),
                media: media, message: nil)
            let partial = try await delivery.issue(.init(facts: .init(reference: downloadStorage, byteCount: 42,
                sha256: hash.sha256WireBytes(), blockManifest: manifest), expiresAt: Date().addingTimeInterval(60), range: range))
            #expect(range.matches(partial))
            #expect(partial.headers.first?.name == "x-resource-range-scope")
            let fields = URLComponents(url: partial.url, resolvingAgainstBaseURL: false)?.queryItems
            #expect(fields?.first { $0.name == "x-oss-additional-headers" }?.value == "range;x-resource-range-scope")

            let service = try ResourceService(resolve: { _,_,_,_ in throw ResourceProviderError.configurationInvalid },
                registry: registry, transports: [transport], maximumBytes: transport.capabilities.maximumBytes,
                allocate: { _ in try storage.allocate() })
            let capabilities = try service.capabilities()
            #expect(capabilities.version == 3 && capabilities.backgroundTransfer)
            #expect(Set(capabilities.uploadModes) == [.httpPut, .httpPartPut] && capabilities.maximumParts == 32)
            #expect(try JSONDecoder().decode(ResourceCapabilities.self, from: JSONEncoder().encode(capabilities)) == capabilities)
            let session = MediaUploadSessionID(uuid: UUID()), bytes: Int64 = 9 * 1_024 * 1_024
            let checksum = try ResourceChecksum(value: String(repeating: "a", count: 64)), now = Date()
            let plans = try await transport.backgroundPlans(mode: .httpPut, mediaID: media,
                contentType: "application/octet-stream", byteCount: bytes, checksum: checksum,
                requestedParts: [], sessionID: session, generation: 2, issuedAt: now, expiresAt: now.addingTimeInterval(300))
            #expect(plans.count == 1)
            let plan = try #require(plans.first), grant = try #require(plan.backgroundAuthorization)
            #expect(plan.mode == .httpPut && plan.byteRange == nil && plan.partNumber == nil)
            #expect(plan.expectedByteCount == bytes && plan.checksum == checksum)
            #expect(grant.scope == .whole(byteCount: bytes, checksum: checksum))
            #expect(grant.sessionID == session && grant.generation == 2 && grant.mediaID == media)
            #expect(plan.url.query?.contains("x-oss-signature=") == true)
            await #expect(throws: ResourceProviderError.unsupportedCapability) {
                try await transport.backgroundPlans(mode: .httpPut, mediaID: media,
                    contentType: "application/octet-stream", byteCount: bytes, checksum: checksum,
                    requestedParts: [1], sessionID: session, generation: 2, issuedAt: now, expiresAt: now.addingTimeInterval(300))
            }
            try await client.shutdown()
        } catch { try? await client.shutdown(); throw error }
    }

    private let query = ["param1": "value1", "+param1": "value3", "|param1": "value4",
                         "+param2": "", "|param2": "", "param2": ""]
    private func signer(token: String? = nil) -> OSSSigner {
        .init(region: "cn-hangzhou", bucket: "bucket",
              credentials: .init(accessKeyID: "ak", accessKeySecret: "sk", securityToken: token))
    }
    // Fixed independent vectors from aliyun/alibabacloud-oss-swift-sdk-v2,
    // Tests/OSSUnitTests/Signer/SignerV4Tests.swift (Apache-2.0).
    @Test func officialHeaderVectors() throws {
        let headers = ["x-oss-head1": "value", "abc": "value", "ZAbc": "value",
                       "XYZ": "value", "content-type": "text/plain"]
        let cases: [(String?, Double, Set<String>, String)] = [
            (nil, 1_702_743_657, [], "e21d18daa82167720f9b1047ae7e7f1ce7cb77a31e8203a7d5f4624fa0284afe"),
            ("token", 1_702_784_856, [], "b94a3f999cf85bcdc00d332fbd3734ba03e48382c36fa4d5af5df817395bd9ea"),
            (nil, 1_702_747_512, ["ZAbc", "abc"], "4a4183c187c07c8947db7620deb0a6b38d9fbdd34187b6dbaccb316fa251212f")
        ]
        for (token, time, additional, expected) in cases {
            let signed = try signer(token: token).authorization(method: "PUT", key: "1234+-/123/1.txt",
                query: query, headers: headers, additionalHeaders: additional, now: Date(timeIntervalSince1970: time))
            #expect(signed["authorization"]?.hasSuffix("Signature=" + expected) == true)
            #expect(signed["x-oss-security-token"] == token)
        }
    }

    @Test func officialURLVector() throws {
        let url = try signer().presignedURL(endpoint: #require(URL(string: "https://bucket.oss-cn-hangzhou.aliyuncs.com")),
            method: "PUT", key: "1234+-/123/1.txt", query: query,
            headers: ["x-oss-head1": "value", "abc": "value", "ZAbc": "value", "XYZ": "value", "content-type": "application/octet-stream"],
            now: Date(timeIntervalSince1970: 1_702_781_677), expiresAt: Date(timeIntervalSince1970: 1_702_782_276))
        #expect(url.absoluteString.contains("x-oss-signature=a39966c61718be0d5b14e668088b3fa07601033f6518ac7b523100014269c0fe"))
        #expect(url.absoluteString.contains("/1234%2B-/123/1.txt?"))
    }

    @Test func rejectsAmbiguousHeadersAndExpiredCapabilities() throws {
        let now = Date()
        #expect(throws: ResourceProviderError.configurationInvalid) {
            _ = try signer().authorization(method: "GET", key: "object", headers: ["Content-Type": "a", "content-type": "b"], now: now)
        }
        #expect(throws: ResourceProviderError.configurationInvalid) {
            _ = try signer().authorization(method: "GET", key: "object", headers: ["x-oss-meta-test": "a\r\nb"], now: now)
        }
        #expect(throws: ResourceProviderError.configurationInvalid) {
            _ = try signer().presignedURL(endpoint: URL(string: "https://bucket.oss-cn-hangzhou.aliyuncs.com")!,
                method: "GET", key: "object", now: now, expiresAt: now)
        }
    }

    @Test func signingCannotExtendFractionalDeadline() throws {
        let start = Date(timeIntervalSince1970: 1_702_781_677.75)
        let end = start.addingTimeInterval(120)
        let url = try signer().presignedURL(endpoint: #require(URL(string: "https://bucket.oss-cn-hangzhou.aliyuncs.com")),
            method: "GET", key: "中文 /+?%", now: start, expiresAt: end)
        #expect(url.absoluteString.contains("x-oss-expires=120"))
        #expect(url.absoluteString.contains("%E4%B8%AD%E6%96%87%20/%2B%3F%25"))
    }
}
