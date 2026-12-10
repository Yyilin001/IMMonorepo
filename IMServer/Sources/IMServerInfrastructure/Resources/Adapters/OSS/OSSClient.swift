import AsyncHTTPClient
import Foundation
import IMServerApplication
import NIOCore

struct OSSResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data
}

/// A lifecycle-owned HTTP connection pool. Redirects cannot forward signed credentials.
public final class OSSClient: Sendable {
    let configuration: OSSConfiguration
    let credentials: OSSCredentialProvider
    private let execute: @Sendable (HTTPClientRequest, Int) async throws -> OSSResponse
    private let close: @Sendable () async throws -> Void

    public convenience init(configuration: OSSConfiguration, credentials: OSSCredentialProvider) {
        let http = HTTPClient(configuration: .init(redirectConfiguration: .disallow))
        self.init(configuration: configuration, credentials: credentials, execute: { request, maximumBytes in
            let response = try await http.execute(request, timeout: .seconds(120))
            let collected = try await response.body.collect(upTo: maximumBytes)
            var headers: [String: String] = [:]
            for (name, value) in response.headers { headers[name.lowercased()] = value }
            return .init(status: Int(response.status.code), headers: headers, body: Data(collected.readableBytesView))
        }, close: { try await http.shutdown() })
    }

    /// The executor receives the final signed request. Production owns its HTTP pool;
    /// deterministic transport verification can supply responses without cloud writes.
    init(configuration: OSSConfiguration, credentials: OSSCredentialProvider,
         execute: @escaping @Sendable (HTTPClientRequest, Int) async throws -> OSSResponse,
         close: @escaping @Sendable () async throws -> Void = {}) {
        self.configuration = configuration; self.credentials = credentials
        self.execute = execute; self.close = close
    }
    public func shutdown() async throws { try await close() }

    func signer() async throws -> OSSSigner {
        try await .init(region: configuration.region, bucket: configuration.bucket, credentials: credentials.load())
    }

    func request(_ method: String, key: String, query: [String: String] = [:],
                 headers: [String: String] = [:], body: ResourceByteStream? = nil,
                 byteCount: Int64 = 0, maximumResponseBytes: Int = 65_536) async throws -> OSSResponse {
        try Task.checkCancellation()
        guard var url = URLComponents(url: configuration.endpoint, resolvingAgainstBaseURL: false) else {
            throw ResourceProviderError.configurationInvalid
        }
        url.percentEncodedPath = "/" + OSSSigner.encode(key, preserveSlash: true)
        if !query.isEmpty { url.percentEncodedQuery = OSSSigner.queryString(query) }
        guard let resolvedURL = url.url else {
            throw ResourceProviderError.configurationInvalid
        }
        let signed = try await signer().authorization(method: method, key: key, query: query,
            headers: headers, additionalHeaders: Set(headers.keys.filter { !$0.hasPrefix("x-oss-") }), now: Date())
        var request = HTTPClientRequest(url: resolvedURL.absoluteString)
        request.method = .init(rawValue: method)
        for (name, value) in signed { request.headers.add(name: name, value: value) }
        if let body {
            request.body = .stream(OSSBodySequence(stream: body), length: .known(byteCount))
        } else if method == "PUT" { request.body = .bytes(Data()) }
        do {
            let response = try await execute(request, maximumResponseBytes)
            try Task.checkCancellation()
            guard response.body.count <= maximumResponseBytes else { throw ResourceProviderError.integrityMismatch }
            return response
        } catch is CancellationError { throw CancellationError()
        } catch {
            try Task.checkCancellation()
            // Transport failures may happen after a PUT commits. Never leak SDK URLs/tokens.
            throw method == "PUT" ? ResourceProviderError.operationOutcomeUnknown : .temporarilyUnavailable
        }
    }

    static func require(_ response: OSSResponse, statuses: Set<Int> = [200]) throws {
        guard !statuses.contains(response.status) else { return }
        switch response.status {
        case 404: throw ResourceProviderError.notFound
        case 409, 412: throw ResourceProviderError.preconditionFailed
        case 429, 503: throw ResourceProviderError.throttled(retryAfter: 1)
        case 500...599: throw ResourceProviderError.temporarilyUnavailable
        default: throw ResourceProviderError.configurationInvalid
        }
    }

    /// No-overwrite is ineffective on enabled/suspended versioned buckets. Fail closed.
    /// A private bucket also prevents unsigned reads of stored resource bytes.
    public func verifyReadiness() async throws {
        let versioning = try await request("GET", key: "", query: ["versioning": ""])
        try Self.require(versioning)
        let versionText = String(decoding: versioning.body, as: UTF8.self)
        guard versionText.contains("VersioningConfiguration"), !versionText.contains("<Status>") else {
            throw ResourceProviderError.configurationInvalid
        }
        let acl = try await request("GET", key: "", query: ["acl": ""])
        try Self.require(acl)
        guard String(decoding: acl.body, as: UTF8.self).contains("<Grant>private</Grant>") else {
            throw ResourceProviderError.configurationInvalid
        }
    }
}

private struct OSSBodySequence: AsyncSequence, Sendable {
    typealias Element = ByteBuffer
    let stream: ResourceByteStream
    struct AsyncIterator: AsyncIteratorProtocol {
        let stream: ResourceByteStream
        mutating func next() async throws -> ByteBuffer? {
            guard let bytes = try await stream.next() else { return nil }
            return ByteBuffer(bytes: bytes)
        }
    }
    func makeAsyncIterator() -> AsyncIterator { .init(stream: stream) }
}
