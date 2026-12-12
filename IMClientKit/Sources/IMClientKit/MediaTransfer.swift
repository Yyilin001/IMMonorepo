import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore
import MediaRangeCore

/// 由已认证媒体边缘返回的临时提供方目标。
///
/// 它刻意既不支持 `Codable` 也不可持久化：
/// 一个已签名 URL 及其头部绝不能进入消息投影、发件箱、日志或备份。
public struct ClientMediaTransferTarget: Equatable, Sendable {
    public let url: URL
    public let headers: [String: String]
    public let expiresAt: Date
    public let expectedByteCount: Int64
    public let checksum: ResourceChecksum
    public let blockManifest: ResourceBlockManifest?
    public let byteRange: ResourceByteRange?
    public let preview: ResourceVariantDescriptor?
    public private(set) var networkConstraints: ResourceDownloadNetworkConstraints = .unrestricted
    public let backgroundDownloadAuthorization: ResourceBackgroundDownloadAuthorization?

    public func restrictingNetwork(to constraints: ResourceDownloadNetworkConstraints) -> Self {
        var copy = self
        copy.networkConstraints = networkConstraints.intersecting(constraints)
        return copy
    }

    public init(downloadPlan:ResourceTransferPlan, preview: ResourceVariantDescriptor? = nil) throws {
        do { _ = try MediaDownloadTargetEnvelope(plan: downloadPlan, preview: preview) }
        catch { throw ClientMediaTransferError.invalidTarget }
        self.preview = preview
        guard let checksum = downloadPlan.checksum else {throw ClientMediaTransferError.invalidTarget}
        self.byteRange = downloadPlan.byteRange
        self.url=downloadPlan.url
        self.headers=Dictionary(uniqueKeysWithValues:downloadPlan.headers.map {($0.name,$0.value)})
        self.expiresAt=downloadPlan.expiresAt
        self.expectedByteCount=downloadPlan.expectedByteCount
        self.checksum=checksum
        self.blockManifest=downloadPlan.blockManifest
        self.backgroundDownloadAuthorization=downloadPlan.backgroundDownloadAuthorization
    }
}

/// 已认证的媒体边缘边界。
///
/// 实现需要获取一个全新的不透明服务端会话，并用它换取目标；
/// 访问令牌必须留在该适配器内部，而不能被复制进提供方目标的请求头。
public protocol ClientMediaDownloadTargetResolver: Sendable {
    func resolveFavoriteTarget(mediaID: MediaID, favoriteID: UUID) async throws -> ClientMediaTransferTarget
    func resolveRangeTarget(mediaID: MediaID, message: MediaMessageLocation?, range: ResourceByteRange,
                            generation: UUID, manifest: ResourceBlockManifest) async throws -> ClientMediaTransferTarget
    func resolveDownloadTarget(mediaID: MediaID, message: MediaMessageLocation?) async throws -> ClientMediaTransferTarget
    func resolveImagePreviewTarget(mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> ClientMediaTransferTarget
}

extension ClientMediaDownloadTargetResolver {
    public func resolveFavoriteTarget(mediaID: MediaID, favoriteID: UUID) async throws -> ClientMediaTransferTarget {
        throw ClientMediaTransferError.authorizationDenied
    }
    public func resolveRangeTarget(mediaID: MediaID, message: MediaMessageLocation?, range: ResourceByteRange,
                                   generation: UUID, manifest: ResourceBlockManifest) async throws -> ClientMediaTransferTarget {
        throw BackgroundTransferError.unsupported
    }
    public func resolveImagePreviewTarget(mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> ClientMediaTransferTarget {
        throw ClientMediaTransferError.invalidTarget
    }
}

/// 用于已认证媒体边缘的、自洽且绑定设备的凭据对。
///
/// 访问令牌只能用于边缘请求，绝不能被复制到最终的对象提供方目标或任何持久化的客户端状态中。
public struct ClientMediaEdgeCredentials: Sendable {
    public let accessToken: String
    public let deviceID: DeviceID
    /// Local monotonic request budget; never encoded or persisted with credentials.
    public let requestDeadline: ContinuousClock.Instant?

    public init(accessToken: String, deviceID: DeviceID, requestDeadline: ContinuousClock.Instant? = nil) {
        self.accessToken = accessToken
        self.deviceID = deviceID; self.requestDeadline = requestDeadline
    }
}

public protocol ClientMediaEdgeCredentialProvider: Sendable {
    func mediaEdgeCredentials() async throws -> ClientMediaEdgeCredentials
}

/// 把 URLSession 与请求/响应校验隔离开，
/// 使解析器测试无需依赖全局 URLProtocol 注册或真实的边缘部署。
public protocol ClientMediaEdgeHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public actor URLSessionMediaEdgeHTTPTransport: ClientMediaEdgeHTTPTransport {
    private let executor: HTTPExecutor
    public init(session: URLSession = SecureURLSession.account) { executor = .init(session: session) }
    public init(executor: HTTPExecutor) { self.executor = executor }
    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await executor.execute(request, budget: .init(timeout: 15, maximumResponseBytes: 524_288), service: "mediaAuthorization")
    }

}

/// 面向与框架无关的 `GET /api/resource-downloads/{mediaID}` 边缘契约的 HTTPS 适配器。
///
/// 该请求刻意使用 no-store 且不重试：
/// 新目标必须反映当前的撤回、成员与设备状态。
public struct HTTPMediaDownloadTargetResolver: ClientMediaDownloadTargetResolver, Sendable {
    private let endpoint: URL
    private let credentials: any ClientMediaEdgeCredentialProvider
    private let transport: any ClientMediaEdgeHTTPTransport

    public init(
        endpoint: URL,
        credentials: any ClientMediaEdgeCredentialProvider,
        transport: any ClientMediaEdgeHTTPTransport = URLSessionMediaEdgeHTTPTransport()
    ) throws {
        guard endpoint.scheme?.lowercased() == "https", endpoint.host != nil else {
            throw ClientMediaTransferError.invalidMediaEdgeEndpoint
        }
        self.endpoint = endpoint
        self.credentials = credentials
        self.transport = transport
    }

    public func resolveDownloadTarget(mediaID: MediaID, message: MediaMessageLocation? = nil) async throws -> ClientMediaTransferTarget {
        try await resolve(mediaID: mediaID, message: message, previewSize: nil)
    }

    public func resolveImagePreviewTarget(mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> ClientMediaTransferTarget {
        try await resolve(mediaID: mediaID, message: message, previewSize: size)
    }

    public func resolveRangeTarget(mediaID: MediaID, message: MediaMessageLocation?, range: ResourceByteRange,
                                   generation: UUID, manifest: ResourceBlockManifest) async throws -> ClientMediaTransferTarget {
        guard manifest.containsWholeBlocks(range) else { throw ClientMediaTransferError.invalidTarget }
        return try await resolve(mediaID: mediaID, message: message, previewSize: nil, interval: (range, generation, manifest))
    }

    public func resolveFavoriteTarget(mediaID: MediaID, favoriteID: UUID) async throws -> ClientMediaTransferTarget {
        try await resolve(mediaID: mediaID, message: nil, previewSize: nil, favoriteID: favoriteID)
    }

    private func resolve(mediaID: MediaID, message: MediaMessageLocation?, previewSize: MediaImagePreviewSize?, favoriteID: UUID? = nil,
                         interval: (ResourceByteRange, UUID, ResourceBlockManifest)? = nil) async throws -> ClientMediaTransferTarget {
        try Task.checkCancellation()
        let edgeCredentials: ClientMediaEdgeCredentials
        do {
            edgeCredentials = try await credentials.mediaEdgeCredentials()
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as HTTPFailure { throw failure } catch let auth as AuthSessionError { throw auth } catch {
            throw ClientMediaTransferError.authorizationUnavailable
        }
        try Task.checkCancellation()
        guard !edgeCredentials.accessToken.isEmpty,
              !edgeCredentials.accessToken.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { throw ClientMediaTransferError.authorizationUnavailable }

        guard var components = URLComponents(url: endpoint.appendingPathComponent(mediaID.rawValue, isDirectory: false), resolvingAgainstBaseURL: false) else {
            throw ClientMediaTransferError.invalidMediaEdgeEndpoint
        }
        if let items = components.queryItems {
            components.queryItems = items.filter { !["room_id", "message_id", "favorite_id"].contains($0.name) }
        }
        if let favoriteID {
            components.queryItems = (components.queryItems ?? []) + [.init(name: "favorite_id", value: favoriteID.uuidString)]
        } else if let message {
            components.queryItems = (components.queryItems ?? []) + [
                .init(name: "room_id", value: message.roomID.rawValue), .init(name: "message_id", value: message.messageID.rawValue)
            ]
        }
        if let items = components.queryItems {
            components.queryItems = items.filter { !["image_size", "range_start", "range_end", "range_generation", "manifest_digest"].contains($0.name) }
        }
        if let (range, generation, manifest) = interval {
            components.queryItems = (components.queryItems ?? []) + [
                .init(name: "range_start", value: String(range.lowerBound)),
                .init(name: "range_end", value: String(range.upperBound)),
                .init(name: "range_generation", value: generation.uuidString),
                .init(name: "manifest_digest", value: manifest.digest.value)
            ]
        }
        if let previewSize { components.queryItems = (components.queryItems ?? []) + [.init(name: "image_size", value: String(previewSize.rawValue))] }
        guard let requestURL = components.url else { throw ClientMediaTransferError.invalidMediaEdgeEndpoint }
        var request = URLRequest(
            url: requestURL,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 15
        )
        request.httpMethod = "GET"
        request.setValue("Bearer \(edgeCredentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(edgeCredentials.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        HTTPRequestDeadline.attach(edgeCredentials.requestDeadline, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ClientMediaTransferError {
            throw error
        } catch let failure as HTTPFailure { throw failure }
        catch let auth as AuthSessionError { throw auth }
        catch {
            throw ClientMediaTransferError.networkFailure
        }
        try Task.checkCancellation()
        switch response.statusCode {
        case 200 where HTTPContract.isJSON(response): break
        case 200: throw ClientMediaTransferError.invalidMediaEdgeResponse
        case 401: throw ClientMediaTransferError.authorizationUnavailable
        case 403: throw ClientMediaTransferError.authorizationDenied
        case 429, 503: throw HTTPFailure.status(response, service: "mediaAuthorization")
        default: throw ClientMediaTransferError.serverStatus(response.statusCode)
        }
        let envelope: MediaDownloadTargetEnvelope
        do {
            guard data.count <= 512*1_024 else {throw ClientMediaTransferError.invalidMediaEdgeResponse}
            envelope = try JSONDecoder().decode(MediaDownloadTargetEnvelope.self, from: data)
            let plan = envelope.plan
            if let (range, generation, manifest) = interval {
                guard plan.mode == .httpRangeGet, plan.byteRange == range, plan.blockManifest == manifest,
                      plan.backgroundDownloadAuthorization?.requestGeneration == generation
                else { throw ClientMediaTransferError.invalidTarget }
            } else if plan.mode != .httpGet { throw ClientMediaTransferError.invalidTarget }
            guard !plan.url.absoluteString.contains(edgeCredentials.accessToken),
                  !plan.headers.contains(where: { $0.value.contains(edgeCredentials.accessToken) })
            else { throw ClientMediaTransferError.invalidTarget }
            if previewSize != nil {
                guard let preview = envelope.preview, preview.key.resource.mediaID == mediaID,
                      preview.key.resource.home == message.map({ .room($0.roomID) }) else { throw ClientMediaTransferError.invalidTarget }
            } else if envelope.preview != nil { throw ClientMediaTransferError.invalidTarget }
            return try .init(downloadPlan: plan, preview: envelope.preview)
        } catch let error as ClientMediaTransferError {
            throw error
        } catch {
            throw ClientMediaTransferError.invalidMediaEdgeResponse
        }
    }
}

/// 文件传输边界。
///
/// 它刻意与目标授权分离，使单元测试无需全局 URLProtocol 或真实网络。
public protocol ClientMediaByteTransfer: Sendable {
    func download(target: ClientMediaTransferTarget, destinationURL: URL) async throws
}

/// 基于 URLSession 的前台媒体字节传输实现。
///
/// 下载计划只授权前台读取；资源上传的后台授权由独立上传协调器处理。
/// 该前台适配器通过 URLSession 的异步 API 继承调用方的取消，
/// 且绝不会把已签名目标写入磁盘。
public actor URLSessionMediaByteTransfer: ClientMediaByteTransfer {
    let transport: any RangeDownloadTransport
    let coordinator = RangeCoordinator<URL>()
    var rebuilding: Set<URL> = []
    private let fileManager: FileManager
    private var active: Set<URL> = []
    private let chunkBytes: Int64
    public init(session: URLSession = SecureURLSession.mediaProvider, fileManager: FileManager = .default,
                scheduler: AccountWorkScheduler? = nil, diagnostics: NetworkDiagnostics? = nil) {
        transport = URLSessionRangeDownloadTransport(session: session,scheduler: scheduler,diagnostics: diagnostics)
        self.fileManager = fileManager; chunkBytes = 1024 * 1024
    }
    public init(transport: any RangeDownloadTransport, chunkBytes: Int64 = 1024 * 1024, fileManager: FileManager = .default) {
        precondition(chunkBytes > 0 && chunkBytes <= 8 * 1024 * 1024)
        self.transport = transport; self.chunkBytes = chunkBytes; self.fileManager = fileManager
    }
    public func download(target: ClientMediaTransferTarget, destinationURL: URL) async throws {
        try Task.checkCancellation()
        guard target.expiresAt > Date() else { throw ClientMediaTransferError.targetExpired }
        guard target.byteRange == nil, target.expectedByteCount >= 0,target.expectedByteCount <= 512 * 1024 * 1024 else { throw ClientMediaTransferError.invalidTarget }
        let destination = destinationURL.standardizedFileURL
        guard destination.isFileURL,!active.contains(destination) else { throw ClientMediaTransferError.uploadStateConflict }
        if fileManager.fileExists(atPath: destination.path) {
            if let manifest = target.blockManifest,
               try VerifiedMediaRange(destination: destination, manifest: manifest).hasCompletedFile() { return }
            throw ClientMediaTransferError.destinationAlreadyExists
        }
        active.insert(destination); defer { active.remove(destination) }
        if let manifest = target.blockManifest {
            try await completeVerified(target: target, destination: destination, manifest: manifest)
            return
        }
        let file = try RangeDownloadFile(destination: destination,target: target)
        var rebuild: (RangeDownloadResponse, Int64)?
        do {
            var verifyCompletedCheckpoint = file.offset == target.expectedByteCount && target.expectedByteCount > 0
            while file.offset < target.expectedByteCount || verifyCompletedCheckpoint {
                verifyCompletedCheckpoint = false
                try Task.checkCancellation()
                let remainingLease = target.expiresAt.timeIntervalSinceNow
                guard remainingLease > 0 else { throw ClientMediaTransferError.targetExpired }
                let start = file.offset
                let priorETag = file.etag
                let end = start == target.expectedByteCount ? start + chunkBytes - 1 : min(target.expectedByteCount - 1,start + chunkBytes - 1)
                var request = URLRequest(url: target.url,cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,timeoutInterval: min(60,remainingLease))
                try target.networkConstraints.apply(to: &request)
                request.httpMethod = "GET"
                for (name,value) in target.headers { request.setValue(value,forHTTPHeaderField: name) }
                request.setValue("bytes=\(start)-\(end)",forHTTPHeaderField:"Range")
                request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
                if let etag = file.etag { request.setValue(etag,forHTTPHeaderField:"If-Range") }
                let progress = ResourceDownloadProgressRequest(context: ResourceDownloadProgressScope.context)
                let transfer: RangeDownloadResponse
                do {
                    transfer = try await transport.stream(request,maximumBytes: max(64 * 1024,target.expectedByteCount),
                        receiveResponse: {
                            try file.accept($0,requestedStart: start,requestedEnd: end)
                            try progress.begin(expectedBytes: file.acceptedResponseBytes)
                        }, consume: {
                            try file.append($0)
                            try progress.consume(byteCount: $0.count)
                        })
                    progress.end()
                } catch { progress.end(); throw error }
                let response = transfer.response
                // A strong unchanged validator associates this rebuilt full body
                // with the already hash-verified local prefix. Publish's complete
                // checksum must still pass before the association becomes evidence.
                if start > 0, response.statusCode == 200, let priorETag,
                   response.value(forHTTPHeaderField: "ETag") == priorETag {
                    rebuild = (transfer, start)
                } else { transfer.record() }
                try file.finishResponse()
                guard file.offset > start || (file.offset == target.expectedByteCount && [200,416].contains(response.statusCode)) else { throw RangeDownloadError.invalidRange }
                // Each Range request drains and releases its byte permit before
                // another chunk is admitted. 200 providers restart from zero.
            }
            try Task.checkCancellation()
            try file.publish(to: destination)
            if let (transfer, prefix) = rebuild {
                let proven: Int64? = transfer.metric.flatMap { $0.bodyBytesReceived >= prefix ? prefix : nil }
                transfer.record(verifiedPrefixBytes: proven)
                rebuild = nil
            }
        } catch {
            // Failed validation, cancellation and missing task counters stay unknown.
            rebuild?.0.record()

            try? file.preserveProgress()
            if (error as? RangeDownloadError) == .versionChanged { try? file.discardProgress() }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
    }
}

/// 前台媒体下载编排：每次解析新的受控目标，再将字节写入调用者指定路径。
///
/// 本类型不管理账号缓存和发布目录；App 负责 partial、关闭栅栏、文件保护与清理。
public struct ClientMediaDownloadService: Sendable {
    private let targetResolver: any ClientMediaDownloadTargetResolver
    private let byteTransfer: any ClientMediaByteTransfer
    var rangeTransfer: URLSessionMediaByteTransfer? { byteTransfer as? URLSessionMediaByteTransfer }
    private let now: @Sendable () -> Date

    public init(targetResolver: any ClientMediaDownloadTargetResolver, byteTransfer: any ClientMediaByteTransfer, now: @escaping @Sendable () -> Date = Date.init) {
        self.targetResolver = targetResolver
        self.byteTransfer = byteTransfer
        self.now = now
    }

    public func authorizedFavoriteTarget(mediaID: MediaID, favoriteID: UUID) async throws -> ClientMediaTransferTarget {
        let target = try await targetResolver.resolveFavoriteTarget(mediaID: mediaID, favoriteID: favoriteID)
        try Task.checkCancellation()
        guard target.byteRange == nil, target.preview == nil else { throw ClientMediaTransferError.invalidTarget }
        guard target.expiresAt > now() else { throw ClientMediaTransferError.targetExpired }
        return target
    }

    public func authorizedTarget(mediaID: MediaID, message: MediaMessageLocation?) async throws -> ClientMediaTransferTarget {
        let target = try await targetResolver.resolveDownloadTarget(mediaID: mediaID, message: message)
        guard target.byteRange == nil else { throw ClientMediaTransferError.invalidTarget }
        try Task.checkCancellation()
        guard target.expiresAt > now() else { throw ClientMediaTransferError.targetExpired }
        return target
    }
    public func authorizedRangeTarget(mediaID: MediaID, message: MediaMessageLocation?, range: ResourceByteRange,
                                      generation: UUID, manifest: ResourceBlockManifest) async throws -> ClientMediaTransferTarget {
        let target = try await targetResolver.resolveRangeTarget(mediaID: mediaID, message: message,
            range: range, generation: generation, manifest: manifest)
        try Task.checkCancellation()
        guard target.expiresAt > now() else { throw ClientMediaTransferError.targetExpired }
        guard target.blockManifest == manifest, target.byteRange == range,
              target.backgroundDownloadAuthorization?.requestGeneration == generation
        else { throw ClientMediaTransferError.invalidTarget }
        return target
    }
    public func imagePreviewTarget(mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> ClientMediaTransferTarget {
        let target = try await targetResolver.resolveImagePreviewTarget(mediaID: mediaID, message: message, size: size)
        guard target.preview != nil, target.expiresAt > now() else { throw ClientMediaTransferError.invalidTarget }
        return target
    }

    public func download(target: ClientMediaTransferTarget, to destination: URL) async throws {
        try Task.checkCancellation()
        guard target.expiresAt > now() else { throw ClientMediaTransferError.targetExpired }
        try await byteTransfer.download(target: target, destinationURL: destination)
    }

    public func download(mediaID: MediaID, message: MediaMessageLocation? = nil, to destinationURL: URL) async throws {
        let target: ClientMediaTransferTarget
        do {
            target = try await targetResolver.resolveDownloadTarget(mediaID: mediaID, message: message)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ClientMediaTransferError {
            throw error
        } catch {
            throw ClientMediaTransferError.authorizationUnavailable
        }
        guard target.expiresAt > now() else { throw ClientMediaTransferError.targetExpired }
        try await byteTransfer.download(target: target, destinationURL: destinationURL)
    }
}

public enum ClientMediaTransferError: Error, Equatable, Sendable {
    case invalidTarget
    case invalidMediaEdgeEndpoint
    case invalidMediaEdgeResponse
    case authorizationUnavailable
    case authorizationDenied
    case targetExpired
    case byteCountMismatch
    case checksumMismatch
    case destinationAlreadyExists
    case invalidResponse
    case serverStatus(Int)
    case networkFailure
    case fileSystemFailure
    case uploadStateConflict
    case scanPending
    case mediaRejected
}
