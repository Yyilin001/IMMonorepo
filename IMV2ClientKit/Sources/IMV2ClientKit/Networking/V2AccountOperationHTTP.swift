import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMV2Core

/// Shared wire contract for account operations that use device-bound credentials.
struct V2AccountOperationHTTP: Sendable {
    private let baseURL: URL
    private let credentials: any V2ClientMediaEdgeCredentialProvider
    private let transport: any V2ClientMediaEdgeHTTPTransport

    init(baseURL: URL, credentials: any V2ClientMediaEdgeCredentialProvider,
         transport: any V2ClientMediaEdgeHTTPTransport) throws {
        guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil,
              baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil else {
            throw V2HTTPFailure(kind: .invalidEndpoint, service: "accountAPI")
        }
        self.baseURL = baseURL
        self.credentials = credentials
        self.transport = transport
    }

    func get(_ path: String, sendsJSONContentType: Bool = true) async throws -> Response {
        try await request(path, body: nil, sendsJSONContentType: sendsJSONContentType)
    }

    func post(_ path: String, body: Data, limit: Int) async throws -> Response {
        try Task.checkCancellation()
        guard body.count <= limit else { throw V2OperationWorkError.invalidRecord }
        return try await request(path, body: body, sendsJSONContentType: true)
    }

    private func request(_ path: String, body: Data?, sendsJSONContentType: Bool) async throws -> Response {
        try Task.checkCancellation()
        let credential = try await credentials.mediaEdgeCredentials()
        try Task.checkCancellation()
        guard !credential.accessToken.isEmpty,
              !credential.accessToken.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw V2ClientMediaTransferError.authorizationUnavailable
        }
        var request = URLRequest(url: baseURL.appending(path: path), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if sendsJSONContentType { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        V2HTTPRequestDeadline.attach(credential.requestDeadline, to: &request)
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        return Response(data: data, http: response)
    }

    struct Response {
        let data: Data
        let http: HTTPURLResponse
        private var isBoundedJSON: Bool { V2HTTPContract.isJSON(http) && data.count <= 65_536 }

        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            guard http.statusCode == 200 else { throw V2HTTPFailure.status(http, service: "accountAPI") }
            guard isBoundedJSON else {
                throw V2HTTPFailure(kind: .invalidResponse, service: "accountAPI", statusCode: http.statusCode)
            }
            return try JSONDecoder().decode(type, from: data)
        }

        func operation<T: Decodable>(_ type: T.Type, identity: V2OperationIdentity, fingerprint: V2OperationFingerprint,
                                     retryHint: (T) -> V2MessageOperationRetryHint?,
                                     deferred: (V2MessageOperationRetryHint) -> T) throws -> T {
            if http.statusCode != 429 && http.statusCode != 503 {
                let result = try decode(type)
                if let hint = retryHint(result), !hint.validates(identity: identity, fingerprint: fingerprint) {
                    throw V2OperationWorkError.identityConflict
                }
                return result
            }
            guard isBoundedJSON, let result = try? JSONDecoder().decode(type, from: data), let hint = retryHint(result) else {
                throw V2HTTPFailure.status(http, service: "accountAPI")
            }
            guard hint.validates(identity: identity, fingerprint: fingerprint) else { throw V2OperationWorkError.identityConflict }
            let now = Date()
            let header = V2RetryAfter.date(from: http.value(forHTTPHeaderField: "Retry-After"), now: now)
                .map { max(0, ceil($0.timeIntervalSince(now) * 1_000)) } ?? 0
            guard header <= 86_400_000 else { throw V2HTTPFailure.status(http, service: "accountAPI", now: now) }
            let delay = max(hint.retryAfterMilliseconds ?? 0, UInt64(header))
            return deferred(try .init(identity: identity, fingerprint: fingerprint, reason: hint.reason,
                                      retryAfterMilliseconds: delay > 0 ? delay : nil))
        }
    }
}
