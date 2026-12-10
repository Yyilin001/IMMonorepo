import IMServerApplication
import IMServerContracts
import Crypto
import Foundation
import IMCore
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 窄传输边界，使 APNs 适配器无需真实提供方即可被测。
///
/// 请求体是通用唤醒载荷，绝不能被写入日志。
public struct PushHTTPRequest: Sendable {
    /// 请求地址。
    public let url: URL
    /// 请求头。
    public let headers: [String: String]
    /// 请求体。
    public let body: Data

    /// 保存请求。
    ///
    /// - Parameters:
    ///   - url: 请求地址。
    ///   - headers: 请求头。
    ///   - body: 请求体。
    public init(url: URL, headers: [String: String], body: Data) {
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// 推送 HTTP 响应。
public struct PushHTTPResponse: Sendable {
    /// HTTP 状态码。
    public let statusCode: Int
    /// 响应体。
    public let body: Data

    /// 保存响应。
    ///
    /// - Parameters:
    ///   - statusCode: HTTP 状态码。
    ///   - body: 响应体，默认空。
    public init(statusCode: Int, body: Data = Data()) {
        self.statusCode = statusCode
        self.body = body
    }
}

/// 推送 HTTP 客户端能力。
public protocol PushHTTPClient: Sendable {
    /// 执行一次 HTTP 请求。
    ///
    /// - Parameter request: 待发送请求。
    /// - Returns: 提供方响应。
    /// - Throws: 网络失败或响应不可解析时抛出。
    func execute(_ request: PushHTTPRequest) async throws -> PushHTTPResponse
}

/// 基于 `URLSession` 的推送 HTTP 客户端。
public struct URLSessionPushHTTPClient: PushHTTPClient {
    private let session: URLSession
    private let requestTimeout: TimeInterval

    /// 构造客户端。
    ///
    /// - Parameters:
    ///   - session: 使用的会话，默认共享会话。
    ///   - requestTimeout: 单次请求超时秒数，需为正的有限值且不超过 60，默认 10 秒。
    ///
    /// 超时越界时直接失败，避免出现无界等待或非法配置。
    public init(session: URLSession = .shared, requestTimeout: TimeInterval = 10) {
        precondition(requestTimeout.isFinite && requestTimeout > 0 && requestTimeout <= 60)
        self.session = session
        self.requestTimeout = requestTimeout
    }

    /// 以 POST 方式执行请求。
    ///
    /// - Parameter request: 待发送请求。
    /// - Returns: 提供方响应。
    /// - Throws: 网络失败时抛出；响应不是 HTTP 响应时抛出
    ///   ``APNSPushProviderError/invalidResponse``。
    public func execute(_ request: PushHTTPRequest) async throws -> PushHTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = requestTimeout
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        let (body, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw APNSPushProviderError.invalidResponse }
        return .init(statusCode: http.statusCode, body: body)
    }
}

/// 推送授权值生成能力。
public protocol APNSAuthorizer: Sendable {
    /// 生成当前时刻使用的授权头取值。
    ///
    /// - Parameter now: 当前时刻。
    /// - Returns: 完整的授权头取值。
    /// - Throws: 配置或时钟不可用时抛出。
    func authorizationValue(now: Date) throws -> String
}

/// 面向 APNs 的 ES256 令牌授权器。
///
/// 私钥由密钥管理系统以 32 字节 P-256 原始私钥的 Base64 形式提供；
/// 本进程既不持久化也不记录它。已签发的提供方 JWT 在 45 分钟窗口内线程安全复用，
/// 既避免高频逐通知做 P-256 ECDSA 签名，也避免触发 APNs 20 分钟最小刷新间隔限制（HTTP 429 `TooManyProviderTokenUpdates`），
/// 同时在 60 分钟硬过期上限前提前轮换。
public struct APNSJWTAuthorizer: APNSAuthorizer {
    private static let tokenRefreshIntervalSeconds: Int64 = 45 * 60

    private struct CachedToken: Sendable {
        let issuedAtSeconds: Int64
        let authorizationHeader: String
    }

    private final class CacheBox: Sendable {
        let mutex = Mutex<CachedToken?>(nil)
    }

    private let teamID: String
    private let encodedHeader: String
    private let privateKey: P256.Signing.PrivateKey
    private let cache = CacheBox()

    /// 校验并以密钥材料构造授权器。
    ///
    /// - Parameters:
    ///   - teamID: 团队标识，去除首尾空白后需非空。
    ///   - keyID: 密钥标识，去除首尾空白后需非空。
    ///   - privateKeyRawBase64: Base64 编码的 32 字节 P-256 私钥。
    /// - Throws: 任一字段为空、密钥无法解码、长度不为 32 字节或不是合法 P-256 私钥标量时抛出
    ///   ``APNSPushProviderError/invalidConfiguration``。
    public init(teamID: String, keyID: String, privateKeyRawBase64: String) throws {
        let normalizedTeamID = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKeyID = keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTeamID.isEmpty, !normalizedKeyID.isEmpty,
              let privateKeyRaw = Data(base64Encoded: privateKeyRawBase64),
              privateKeyRaw.count == 32
        else { throw APNSPushProviderError.invalidConfiguration }
        let parsedKey: P256.Signing.PrivateKey
        do {
            parsedKey = try P256.Signing.PrivateKey(rawRepresentation: privateKeyRaw)
        } catch {
            throw APNSPushProviderError.invalidConfiguration
        }
        self.teamID = normalizedTeamID
        self.encodedHeader = try jsonBase64URL(["alg": "ES256", "kid": normalizedKeyID])
        self.privateKey = parsedKey
    }

    /// 生成或复用当前 45 分钟有效期窗口内的 APNs 授权头取值。
    ///
    /// 载荷为固定算法与密钥标识的头部加上团队与签发时刻的声明，
    /// 签发时刻必须非负且可写入 `Int64`。
    ///
    /// - Parameter now: 当前时刻。
    /// - Returns: 形如 `bearer <头部>.<声明>.<签名>` 的取值。
    /// - Throws: 时刻不可表示时抛出 ``APNSPushProviderError/invalidConfiguration``；
    ///   JSON 序列化或签名失败时抛出对应错误。
    public func authorizationValue(now: Date) throws -> String {
        let issuedAt = now.timeIntervalSince1970
        guard issuedAt >= 0, let signedIssuedAt = Int64(exactly: issuedAt.rounded(.towardZero)) else {
            throw APNSPushProviderError.invalidConfiguration
        }
        return try cache.mutex.withLock { cached in
            if let cached,
               signedIssuedAt >= cached.issuedAtSeconds,
               (signedIssuedAt - cached.issuedAtSeconds) < Self.tokenRefreshIntervalSeconds {
                return cached.authorizationHeader
            }
            let claims = try jsonBase64URL(["iss": teamID, "iat": signedIssuedAt])
            let signingInput = "\(encodedHeader).\(claims)"
            let signature = try privateKey.signature(for: Data(signingInput.utf8))
            let headerValue = "bearer \(signingInput).\(base64URL(signature.rawRepresentation))"
            cached = CachedToken(issuedAtSeconds: signedIssuedAt, authorizationHeader: headerValue)
            return headerValue
        }
    }
}

/// APNs 推送提供方错误。
public enum APNSPushProviderError: Error, Equatable, Sendable {
    /// 提供方配置非法。
    case invalidConfiguration
    /// 响应不可解析或不是 HTTP 响应。
    case invalidResponse
    /// 提供方返回可重试的失败状态。
    case providerRejected
}

/// APNs `alert`（priority 10 + `mutable-content: 1`）离线推送请求构造与响应分类工具。
///
/// 线上载荷仅包含通用占位文案与不透明会话/消息标识，绝不包含明文聊天正文、发送者昵称或访问令牌；
/// iOS 收到推送后由 `NotificationServiceExtension` 在系统富化窗口内按设备拉取凭据补全通知展示。
enum APNSAlertWireSupport {
    static let fallbackTitle = "新消息"
    static let fallbackMessageBody = "你收到了一条新消息"
    static let fallbackMentionBody = "有人在会话中提及了你"

    static func endpointURL(for endpoint: PushDeviceEndpoint) -> URL? {
        let host: String
        switch endpoint.environment {
        case .development: host = "https://api.sandbox.push.apple.com"
        case .production: host = "https://api.push.apple.com"
        }
        return URL(string: "\(host)/3/device/\(endpoint.token)")
    }

    static func validAPNSToken(_ token: String) -> Bool {
        token.utf8.count == 64 && token.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102)
        }
    }

    static func isTerminalEndpointRejection(statusCode: Int, body: Data) -> Bool {
        guard statusCode == 400 || statusCode == 410,
              let response = try? ServerJSON.decode(APNSErrorBody.self, from: body)
        else { return false }
        return ["BadDeviceToken", "DeviceTokenNotForTopic", "Unregistered"].contains(response.reason)
    }

    static func makeAlertRequest(
        url: URL,
        authorization: String,
        topic: String,
        collapseID: String,
        threadID: String?,
        fallbackBody: String,
        badge: Int? = nil,
        metadata: [String: Any]?
    ) throws -> PushHTTPRequest {
        var aps: [String: Any] = [
            "alert": [
                "title": fallbackTitle,
                "body": fallbackBody,
            ],
            "content-available": 1,
            "mutable-content": 1,
            "sound": "default",
        ]
        if let threadID {
            aps["thread-id"] = threadID
        }
        if let badge {
            aps["badge"] = max(0, badge)
        }
        var root: [String: Any] = ["aps": aps]
        if let metadata {
            root["im"] = metadata
        }
        let body = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        var headers: [String: String] = [
            "authorization": authorization,
            "apns-topic": topic,
            "apns-push-type": "alert",
            "apns-priority": "10",
            "content-type": "application/json",
        ]
        if !collapseID.isEmpty, collapseID.utf8.count <= 64 {
            headers["apns-collapse-id"] = collapseID
        }
        return PushHTTPRequest(url: url, headers: headers, body: body)
    }
}

private struct APNSErrorBody: Decodable {
    let reason: String
}

/// 用键序稳定的 JSON 序列化后编码为 URL 安全 Base64。
///
/// - Parameter object: 待序列化对象。
/// - Returns: 无填充的 URL 安全 Base64 字符串。
/// - Throws: 序列化失败时抛出。
private func jsonBase64URL(_ object: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return base64URL(data)
}

/// 编码为无填充的 URL 安全 Base64。
///
/// - Parameter data: 待编码数据。
/// - Returns: 把 `+`、`/` 替换为 `-`、`_` 并去掉 `=` 的字符串。
private func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
