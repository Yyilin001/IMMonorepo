import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

public struct HTTPResourceUploadClient: BackgroundResourceUploadControlling, ResourceCapabilityReading {
    private let endpoint: URL
    private let credentials: any ClientMediaEdgeCredentialProvider
    private let transport: any ClientMediaEdgeHTTPTransport

    public init(endpoint: URL, credentials: any ClientMediaEdgeCredentialProvider, transport: any ClientMediaEdgeHTTPTransport) throws {
        guard endpoint.scheme == "https", endpoint.host != nil, endpoint.user == nil, endpoint.password == nil else { throw ClientMediaTransferError.invalidMediaEdgeEndpoint }
        self.endpoint = endpoint; self.credentials = credentials; self.transport = transport
    }
    public func capabilities() async throws -> ResourceCapabilities {
        try await send(path: nil, body: Optional<Bool>.none,
                       capabilityEndpoint: endpoint.deletingLastPathComponent().appendingPathComponent("resource-capabilities"))
    }
    public func create(_ request: ResourceUploadRequest) async throws -> ResourceUploadSession {
        let result: ResourceUploadSession = try await send(path: nil, body: request)
        guard result.mediaID == request.mediaID else { throw ClientMediaTransferError.invalidMediaEdgeResponse }
        switch request.usage {
        case .messageAttachment(let room), .groupAvatar(let room):
            guard result.locator.home == .room(room) else { throw ClientMediaTransferError.invalidMediaEdgeResponse }
        case .userAvatar:
            // Exact account identity is enforced by the account-bound journal.
            guard case .account = result.locator.home else { throw ClientMediaTransferError.invalidMediaEdgeResponse }
        }
        return result
    }
    public func status(_ locator: ResourceUploadLocator) async throws -> ResourceUploadSession {
        let result: ResourceUploadSession = try await send(path: "status", body: locator)
        guard result.locator == locator else { throw ClientMediaTransferError.invalidMediaEdgeResponse }
        return result
    }
    public func target(_ session: ResourceUploadSession) async throws -> ResourceTransferPlan? {
        try await target(session, background: false)
    }
    public func backgroundTarget(_ session: ResourceUploadSession) async throws -> ResourceTransferPlan? {
        try await target(session, background: true)
    }
    private func target(_ session: ResourceUploadSession, background: Bool) async throws -> ResourceTransferPlan? {
        let plans: [ResourceTransferPlan] = try await send(path: "targets", body: ResourceUploadTargetsRequest(locator: session.locator, generation: session.generation, background: background), validating: { plans, businessToken in
            guard plans.allSatisfy({ plan in
                !plan.headers.contains(where: { $0.value.contains(businessToken) }) && !plan.url.absoluteString.contains(businessToken)
            }) else { throw ClientMediaTransferError.invalidTarget }
        })
        guard plans.count <= 1, plans.allSatisfy({ $0.mode == .httpPut || $0.mode == .httpPartPut }) else { throw ClientMediaTransferError.invalidTarget }
        guard plans.allSatisfy({ ($0.backgroundAuthorization != nil) == background }) else { throw ClientMediaTransferError.invalidTarget }
        return plans.first
    }
    public func finalize(_ session: ResourceUploadSession) async throws -> ResourceUploadSession {
        try requireBoundResponse(await send(path: "finalize", body: ResourceUploadFinalizeRequest(locator: session.locator, generation: session.generation, parts: session.confirmedParts)), for: session)
    }
    public func cancel(_ session: ResourceUploadSession) async throws -> ResourceUploadSession {
        try requireBoundResponse(await send(path: "cancel", body: ResourceUploadCancelRequest(locator: session.locator, generation: session.generation)), for: session)
    }
    private func requireBoundResponse(_ result: ResourceUploadSession, for session: ResourceUploadSession) throws -> ResourceUploadSession {
        guard result.locator == session.locator, result.mediaID == session.mediaID, result.generation >= session.generation else {
            throw ClientMediaTransferError.invalidMediaEdgeResponse
        }
        return result
    }
    private func send<Request: Encodable & Sendable, Response: Decodable & Sendable>(path: String?, body: Request, capabilityEndpoint: URL? = nil, validating: (@Sendable (Response, String) throws -> Void)? = nil) async throws -> Response {
        try Task.checkCancellation()
        let credential = try await credentials.mediaEdgeCredentials()
        try Task.checkCancellation()
        guard !credential.accessToken.isEmpty, !credential.accessToken.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw ClientMediaTransferError.authorizationUnavailable }
        var request = URLRequest(url: capabilityEndpoint ?? path.map { endpoint.appendingPathComponent($0) } ?? endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: capabilityEndpoint == nil ? 30 : 5)
        request.httpMethod = capabilityEndpoint == nil ? "POST" : "GET"
        if capabilityEndpoint == nil { request.httpBody = try JSONEncoder().encode(body) }
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        HTTPRequestDeadline.attach(credential.requestDeadline, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard data.count <= 512 * 1_024 else { throw ClientMediaTransferError.invalidMediaEdgeResponse }
        switch response.statusCode {
        case 200...299 where HTTPContract.isJSON(response): break
        case 401: throw ClientMediaTransferError.authorizationUnavailable
        case 403: throw HTTPFailure.status(response, service: "resourceUpload")
        case 409: throw ClientMediaTransferError.uploadStateConflict
        default: throw HTTPFailure.status(response, service: "resourceUpload")
        }
        let decoded: Response
        do { decoded = try JSONDecoder().decode(Response.self, from: data) }
        catch { throw ClientMediaTransferError.invalidMediaEdgeResponse }
        try validating?(decoded, credential.accessToken)
        return decoded
    }
}

/// Declarative HTTP executor. The secure provider session rejects redirects and
/// has neither account cookies nor a disk URL cache. No business bearer is copied.
public actor URLSessionResourcePlanExecutor: ResourcePlanExecuting {
    private let session: URLSession
    private let scheduler: AccountWorkScheduler?
    private let diagnostics: NetworkDiagnostics?
    public init(session: URLSession = SecureURLSession.mediaProvider,scheduler: AccountWorkScheduler? = nil, diagnostics: NetworkDiagnostics? = nil) { self.session = session; self.scheduler = scheduler; self.diagnostics = diagnostics }
    public func upload(fileURL: URL, plan: ResourceTransferPlan) async throws {
        try Task.checkCancellation()
        guard (plan.mode == .httpPut || plan.mode == .httpPartPut), plan.formFields.isEmpty,
              plan.url.scheme == "https", plan.url.host != nil,
              plan.url.user == nil, plan.url.password == nil, plan.url.fragment == nil else { throw ClientMediaTransferError.invalidTarget }
        guard plan.expiresAt > Date() else { throw ClientMediaTransferError.targetExpired }
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard let sourceBytes = (attributes[.size] as? NSNumber)?.int64Value else { throw ClientMediaTransferError.byteCountMismatch }
        // The engine supplies an immutable managed slice for multipart plans.
        // Byte transport does not own any filesystem publication or cleanup.
        guard sourceBytes == plan.expectedByteCount,
              plan.mode == .httpPartPut ? plan.byteRange?.byteCount == sourceBytes : plan.byteRange == nil else { throw ClientMediaTransferError.byteCountMismatch }
        let transferFile = fileURL
        try Task.checkCancellation()
        guard plan.expiresAt > Date() else { throw ClientMediaTransferError.targetExpired }
        var request = URLRequest(url: plan.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 60)
        request.httpMethod = plan.mode.httpMethod
        for header in plan.headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
        let transportDeadline = ContinuousClock.now.advanced(by: .seconds(min(60,plan.expiresAt.timeIntervalSinceNow)))
        let deadline = min(transportDeadline, HTTPRequestDeadline.deadline(for: request) ?? transportDeadline, HTTPRequestDeadline.current ?? transportDeadline)
        let permit = try await scheduler?.acquire(.init(service: "mediaProvider",priority: NetworkWorkScope.context?.priority ?? .interactive,kind: .byteTransfer(.upload),isRetry: NetworkWorkScope.context?.isRetry ?? false),deadline: deadline)
        do {
            let http = try await BoundedFileUpload(session: session, diagnostics: diagnostics, metricMode: plan.mode == .httpPartPut ? .multipartUpload : .upload).send(request,file: transferFile,deadline: deadline)
            if [429,503].contains(http.statusCode), let retry = RetryAfter.date(from: http.value(forHTTPHeaderField: "Retry-After")) {
                await scheduler?.coolDown(service: "mediaProvider", for: retry.timeIntervalSinceNow)
            }
            try Task.checkCancellation()
            guard (200...299).contains(http.statusCode) else { throw HTTPFailure.status(http,service: "mediaProvider") }
            if let permit { _ = await scheduler?.release(permit) }
        } catch {
            if let failure = error as? HTTPFailure, [429,503].contains(failure.statusCode ?? 0), let retry = failure.retryAfter {
                await scheduler?.coolDown(service: "mediaProvider", for: retry.timeIntervalSinceNow)
            }
            if let permit { _ = await scheduler?.release(permit) }
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
    }
}
