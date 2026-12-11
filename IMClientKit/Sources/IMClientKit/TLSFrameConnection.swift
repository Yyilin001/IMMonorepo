import Foundation
import IMCompression
import IMCore
import IMClientNetwork

enum MessageSendConnectionScope {
    @TaskLocal static var generation: UUID?
}

/// 连接握手后返回的身份与协商结果快照；初始化仅保存字段，不执行认证或版本校验。
public struct AuthenticatedClientSession: Equatable, Sendable {
    /// 服务器认证的用户。
    public let userID: UserID
    /// 本次绑定设备。
    public let deviceID: DeviceID
    /// 协商版本。
    public let protocolVersion: UInt8
    /// 协商能力配置。
    public let capabilityProfile: String
    /// 协商压缩算法，nil 表示未启用。
    public let frameCompression: NegotiatedFrameCompression?
    /// 可选进程内连接代际身份，用于使旧任务失效。
    public let connectionID: UUID?
    /// Nil unless both peers explicitly negotiated author supplements.
    public let authorPresentationStreamID: UUID?

    /// 保存连接或提示快照，不执行字段范围及跨字段一致性校验。
    ///
    /// - Parameters:
    ///   - userID: 服务器认证的用户。
    ///   - deviceID: 本次绑定设备。
    ///   - protocolVersion: 协商版本。
    ///   - capabilityProfile: 协商能力配置。
    ///   - frameCompression: 协商压缩算法，nil 表示未启用。
    ///   - connectionID: 可选进程内连接代际身份，用于使旧任务失效。
    public init(
        userID: UserID,
        deviceID: DeviceID,
        protocolVersion: UInt8,
        capabilityProfile: String,
        frameCompression: NegotiatedFrameCompression? = nil,
        connectionID: UUID? = nil,
        authorPresentationStreamID: UUID? = nil
    ) {
        self.userID = userID
        self.deviceID = deviceID
        self.protocolVersion = protocolVersion
        self.capabilityProfile = capabilityProfile
        self.frameCompression = frameCompression
        self.connectionID = connectionID
        self.authorPresentationStreamID = authorPresentationStreamID
    }
}

/// 用户同步可用性提示，只用于唤醒正常拉取，不证明对应水位已投递或落盘。
public struct SyncAvailabilityHint: Equatable, Sendable {
    /// 提示事件编号，不是消息已应用的凭证。
    public let eventID: UInt64
    /// 服务端提示的用户同步高水位。
    public let highWatermark: UInt64

    /// 保存连接或提示快照，不执行字段范围及跨字段一致性校验。
    ///
    /// - Parameters:
    ///   - eventID: 提示事件编号，不是消息已应用的凭证。
    ///   - highWatermark: 服务端提示的用户同步高水位。
    public init(eventID: UInt64, highWatermark: UInt64) {
        self.eventID = eventID
        self.highWatermark = highWatermark
    }
}

/// 房间事件的非权威前台提示，可附带用于加速的事件批次。
///
/// 连续私聊事件可由上层即时应用；缺失、重复或间隔仍应使用持久化房间游标恢复。
public struct GroupEventAvailabilityHint: Equatable, Sendable {
    /// 提示所属房间。
    public let roomID: RoomID
    /// 提示的房间高水位。
    public let highWatermark: UInt64
    /// 可选加速事件批次，可靠恢复仍以持久化游标为准。
    public let liveEvents: [ClientGroupEvent]

    /// 保存连接或提示快照，不执行字段范围及跨字段一致性校验。
    ///
    /// - Parameters:
    ///   - roomID: 提示所属房间。
    ///   - highWatermark: 提示的房间高水位。
    ///   - liveEvents: 可选加速事件批次，可靠恢复仍以持久化游标为准。
    public init(
        roomID: RoomID,
        highWatermark: UInt64,
        liveEvents: [ClientGroupEvent] = []
    ) {
        self.roomID = roomID
        self.highWatermark = highWatermark
        self.liveEvents = liveEvents
    }

    /// H 是提交水位，不是本帧正文的尾序号。保留同 H、较低 H 及暂时不连续的
    /// 正文，消费端只应用连续前缀。超过预算保留较新的正文，缺失部分仍可靠补拉。
    func coalescing(with newer: Self) -> Self {
        guard roomID == newer.roomID else { return newer }
        let head = max(highWatermark, newer.highWatermark)
        var bySequence: [UInt64: ClientGroupEvent] = [:]
        for event in liveEvents + newer.liveEvents {
            guard event.roomSequence > 0, event.roomSequence <= head else {
                return .init(roomID: roomID, highWatermark: head)
            }
            if let previous = bySequence[event.roomSequence], previous != event {
                // Conflicting optional bodies cannot establish a trustworthy prefix.
                return .init(roomID: roomID, highWatermark: head)
            }
            bySequence[event.roomSequence] = event
        }
        var retained: [ClientGroupEvent] = []
        var bytes = 0
        for sequence in bySequence.keys.sorted(by: >) {
            let event = bySequence[sequence]!
            let size = event.payload.count + 128
            guard retained.count < GroupEventLogLimits.maximumPageSize,
                  size <= Self.maximumLiveBytes - bytes else { break }
            retained.append(event); bytes += size
        }
        return .init(roomID: roomID, highWatermark: head, liveEvents: retained.reversed())
    }

    static let maximumLiveBytes = 1_048_576
    var estimatedLiveBytes: Int { liveEvents.reduce(128) { $0 + $1.payload.count + 128 } }

}

/// 供单个应用所属消费者等待的尽力同步提示来源；收到提示后仍须执行正常拉取与确认。
public protocol SyncAvailabilityHintSource: Sendable {
    /// 等待下一个用户同步提示；要求单消费者，取消和连接错误通过抛出报告。
    func nextAvailabilityHint() async throws -> SyncAvailabilityHint
}

/// 每连接单个前台房间详情消费者的提示来源，与用户同步提示分离，避免一次房间唤醒触发全账户同步。
public protocol GroupEventAvailabilityHintSource: Sendable {
    /// 等待下一个房间提示；要求单消费者，不保证每个提示单独送达。
    func nextGroupEventAvailabilityHint() async throws -> GroupEventAvailabilityHint
}

/// 在线与输入状态的临时展示事件，不属于持久化消息同步。
public enum LiveActivityEvent: Equatable, Sendable {
    /// 在线状态及其有效期。
    case presence(PresenceState)
    /// 输入状态及其有效期。
    case typing(TypingState)
}

/// 由前台会话拥有单个消费者的活动事件来源；允许丢失的租约提示不能替代可靠消息同步。
public protocol LiveActivityEventSource: Sendable {
    /// 等待临时在线或输入事件；单消费者持有其前台生命周期，错误通过抛出报告。
    func nextLiveActivityEvent() async throws -> LiveActivityEvent
}

/// 面向应用协调器的连接与认证生命周期边界。
///
/// 凭证选择和 Keychain 策略由上层负责，接口可用于不打开 socket 的身份处理测试。
public protocol RealtimeConnection: Sendable {
    /// 建立连接并执行能力协商和设备认证。
    ///
    /// - Parameters:
    ///   - accessToken: 上层提供的访问令牌。
    ///   - deviceID: 要绑定的设备。
    ///   - supportedCapabilityProfiles: 客户端可接受的能力配置。
    /// - Returns: 认证身份与协商结果。
    /// - Throws: 连接、协商、认证或取消错误。
    ///
    /// 调用方仍需按账户上下文核对身份并管理后续会话生命周期。
    func connectAndAuthenticate(
        accessToken: String,
        deviceID: DeviceID,
        supportedCapabilityProfiles: Set<String>
    ) async throws -> AuthenticatedClientSession
    /// 结束当前连接生命周期；具体实现负责取消请求与通知等待者，不表示删除持久化凭证或本地数据。
    func disconnect() async
}

/// 运行时使用的会话连接边界，凭证准备由实现封装，与发送单帧请求的能力分离。
public protocol RealtimeSessionConnecting: Sendable {
    /// 建立会话并返回认证结果，凭证策略由具体实现负责，失败通过抛出报告。
    func connect() async throws -> AuthenticatedClientSession
    /// 结束当前连接生命周期；具体实现负责取消请求与通知等待者，不表示删除持久化凭证或本地数据。
    func disconnect() async
}

/// 平台无关的已认证 TLS 帧连接，拥有请求关联、读取任务与提示缓冲。
///
/// 连接工厂的生产实现使用 TLS 1.3 和平台信任校验，网络进入 `.ready` 后才发送握手。
/// 每轮连接持有独立代际与接收缓冲，异步操作恢复时核对代际，防止旧回调影响替换连接。
public actor TLSFrameConnection: AuthenticatedFrameTransport, SyncAvailabilityHintSource, GroupEventAvailabilityHintSource, AccountRoomChangeSource, LiveActivityEventSource, AuthorPresentationSource, RealtimeConnection, RealtimeCoverageSource, RoomProgressConnection {
    /// 每代创建新字节连接的工厂。
    public nonisolated let serverTime = ServerTimeAnchor()
    private let connectionFactory: @Sendable () -> any TLSByteConnection
    /// 当前连接允许占用的在途关联槽位上限。
    private let maximumPendingRequests: Int
    /// 帧与缓冲预算。
    private let limits: FrameLimits
    /// 握手及运行期 protobuf 解码深度上限。
    private let maximumProtobufMessageDepth: Int
    /// 连接启动与单请求等待的独立期限。
    private let requestTimeout: Duration
    /// 仅在连接 actor 内使用的单代接收缓冲。
    ///
    /// 挂起读取持有自身代际的对象，替换连接会使用新对象，旧字节不能追加到新的解码器。
    private final class InboundState {
        /// 此缓冲所属的连接代际。
        let generation: UUID
        /// 处理分片与拼接的增量帧解码器。
        var decoder: FrameDecoder
        /// 已拆出但尚未交付的同代帧。
        var frames: [Frame] = []
        /// 创建指定代际的独立解码器，使用连接帧预算。
        init(generation: UUID, limits: FrameLimits) {
            self.generation = generation
            decoder = .init(limits: limits)
        }
    }
    /// 当前连接的增量缓冲对象，断开时分离。
    private var inboundState: InboundState?
    /// 当前底层字节连接。
    private var connection: (any TLSByteConnection)?
    /// 当前连接代际，关闭前先清空以阻止旧回调。
    private var connectionID: UUID?
    /// 认证成功后才设置的协商版本。
    private var authenticatedVersion: UInt8?
    private var messageSendReadiness: MessageSendRealtimeReadiness?
    private var coverageStates: [String: RealtimeCoverageState] = [:]
    private var coverageRevisions: [RealtimeCoverageState.Scope: UInt64] = [:]
    private var coverageScopeGenerations: [RealtimeCoverageState.Scope: UInt64] = [:]
    // Fixed five-kind terminal fences remain after dropping an Ended snapshot.
    private var coverageEndedGenerations: [RealtimeCoverageState.Scope: UInt64] = [:]
    private var coverageContinuation: AsyncStream<RealtimeCoverageState>.Continuation?

    /// 握手选定的压缩方式，关闭时清空。
    private var negotiatedFrameCompression: NegotiatedFrameCompression?
    private let supportsAuthorPresentationDelta: Bool
    /// Explicit test-only fault injection after decoding genuine room notifications.
    /// Nil in normal App assembly; never affects authentication or control frames.
    private let testRoomNotificationInterceptor: (@Sendable (String, UInt64, Int) -> Bool)?
    private var authorPresentationInbox: AuthorPresentationInbox?
    private var authorPresentationWaiter: Waiter<ReceivedAuthorPresentationDelta>?
    /// 关联请求的内部身份、可选等待者及发送和超时任务。
    private struct PendingResponse {
        /// 区分相同请求号不同生命周期的内部身份。
        let id: UUID
        let command: FrameCommand
        let authorView: AuthorPresentationView?
        /// 调用者等待句柄；nil 表示调用者已取消但线上请求仍占位。
        var continuation: CheckedContinuation<Frame, Error>?
        /// 独立超时任务，取消等待者后仍保留。
        let deadline: Task<Void, Never>
        /// 底层发送任务，由响应清理或连接关闭结束其所有权。
        let sendTask: Task<Void, Never>
        let holdsAdmission: Bool
        var callerCancelled = false
    }
    /// 带内部身份的单次提示等待句柄，供取消回调核对并避免误取消后来的等待。
    private struct Waiter<Value: Sendable> {
        /// 单次等待的唯一身份。
        let id: UUID
        /// 交付事件或错误的 continuation。
        let continuation: CheckedContinuation<Value, Error>
        /// 用事件恢复等待者；调用方必须先移除持有引用以保证只完成一次。
        func resume(returning value: Value) { continuation.resume(returning: value) }
        /// 用错误恢复等待者；一次性完成由持有此值的 actor 状态保证。
        func resume(throwing error: any Error) { continuation.resume(throwing: error) }
    }
    // A nil continuation means cancelledOnWire. Its deadline and capacity
    // slot remain owned by this connection until the reply or generation close.
    /// 按协议请求号保存关联记录，包括 continuation 已清空的取消请求；这些记录仍占用容量。
    private var responseWaiters: [UInt64: PendingResponse] = [:]
    /// The initiating command, rather than whichever background consumer first
    /// observes the resulting transport closure. Contains no request payload.
    private var timedOutCommand: FrameCommand?
    public func lastTimedOutCommand() -> FrameCommand? { timedOutCommand }
    private let workScheduler: AccountWorkScheduler?
    private let workService: String
    private var accountRoomInbox = AccountRoomChangeInbox()
    private var accountRoomWaiter: Waiter<AccountRoomChange>?
    /// 唯一用户同步提示等待者。
    private var availabilityWaiter: Waiter<SyncAvailabilityHint>?
    /// 待消费的用户同步提示，保留较高水位。
    private var pendingAvailabilityHint: SyncAvailabilityHint?
    /// 唯一房间提示等待者。
    private var groupEventAvailabilityWaiter: Waiter<GroupEventAvailabilityHint>?
    /// 合并后的待消费房间提示。
    private var roomEventInbox = RoomEventInbox()
    /// 唯一活动事件等待者。
    private var liveActivityWaiter: Waiter<LiveActivityEvent>?
    /// 待消费的活动事件队列，最多保留最新 16 项。
    private var pendingLiveActivityEvents: [LiveActivityEvent] = []
    /// 当前代际的常驻读取任务。
    private var readerTask: Task<Void, Never>?

    /// 配置生产 TLS 连接，不立即建立网络会话。
    ///
    /// - Parameters:
    ///   - endpoint: 主机和非零端口。
    ///   - frameLimits: 帧及接收缓冲预算。
    ///   - maximumProtobufMessageDepth: 正的 protobuf 嵌套深度上限。
    ///   - requestTimeout: 正的连接或单次请求超时，默认 20 秒，不是整个多阶段握手的总预算。
    ///   - maximumPendingRequests: 正的在途请求上限，默认 256。
    ///   - supportsAuthorPresentationDelta: 前台所有者负责 nonce 续期及展示消费后才启用，默认关闭。
    ///
    /// 非法深度、超时或请求上限触发前置条件失败。
    public init(
        endpoint: RealtimeEndpoint,
        frameLimits: FrameLimits,
        maximumProtobufMessageDepth: Int = ProtobufFrameCodec.defaultMaximumMessageDepth,
        requestTimeout: Duration = .seconds(20),
        maximumPendingRequests: Int = 256,
        supportsAuthorPresentationDelta: Bool = false,
        workScheduler: AccountWorkScheduler? = nil,
        workService: String = "realtime",
        testRoomNotificationInterceptor: (@Sendable (String, UInt64, Int) -> Bool)? = nil
    ) {
        precondition(maximumProtobufMessageDepth > 0)
        self.connectionFactory = { SystemTLSByteConnection.make(endpoint: endpoint) }
        precondition(maximumPendingRequests > 0 && requestTimeout > .zero)
        self.maximumPendingRequests = maximumPendingRequests
        self.supportsAuthorPresentationDelta = supportsAuthorPresentationDelta
        self.testRoomNotificationInterceptor = testRoomNotificationInterceptor
        self.workScheduler = workScheduler
        self.workService = workService
        self.limits = frameLimits
        self.maximumProtobufMessageDepth = maximumProtobufMessageDepth
        self.requestTimeout = requestTimeout
    }

    /// 注入平台字节连接或测试连接；使用默认 protobuf 深度，超时与在途上限必须为正。
    public init(
        connectionFactory: @escaping @Sendable () -> any TLSByteConnection,
        frameLimits: FrameLimits,
        requestTimeout: Duration = .seconds(20),
        maximumPendingRequests: Int = 256,
        supportsAuthorPresentationDelta: Bool = false,
        workScheduler: AccountWorkScheduler? = nil,
        workService: String = "realtime"
    ) {
        precondition(maximumPendingRequests > 0 && requestTimeout > .zero)
        self.connectionFactory = connectionFactory
        self.maximumPendingRequests = maximumPendingRequests
        self.supportsAuthorPresentationDelta = supportsAuthorPresentationDelta
        self.testRoomNotificationInterceptor = nil
        self.workScheduler = workScheduler
        self.workService = workService
        limits = frameLimits
        maximumProtobufMessageDepth = ProtobufFrameCodec.defaultMaximumMessageDepth
        self.requestTimeout = requestTimeout
    }

    /// 建立新连接，协商当前协议版本并认证设备。
    ///
    /// - Parameters:
    ///   - accessToken: 非空访问令牌。
    ///   - deviceID: 握手和认证均使用的设备身份。
    ///   - supportedCapabilityProfiles: 非空的可接受能力集合，握手按排序后发送。
    /// - Returns: 通过设备、能力配置和压缩回显校验的身份及连接代际。
    /// - Throws: 输入无效、已有连接、网络、协商、认证或取消错误。
    ///
    /// 握手只提供当前协议版本并声明支持 zlib；认证响应必须重复相同的设备与协商结果。
    /// 用户身份由响应构造，上层仍需与账户上下文核对。认证完成后才启动常驻读取任务。
    /// 异常会按本次代际关闭连接，不清理已经替换的新连接。
    public func connectAndAuthenticate(accessToken: String, deviceID: DeviceID, supportedCapabilityProfiles: Set<String>) async throws -> AuthenticatedClientSession {
        guard !accessToken.isEmpty, !supportedCapabilityProfiles.isEmpty,
              let deviceBytes = deviceID.wireBytes else { throw TLSFrameConnectionError.authenticationFailed }
        guard connection == nil else { throw TLSFrameConnectionError.connectionFailed }
        let generation = UUID()
        do {
            try await connect(generation: generation)
            var hello = IMEnvelope()
            hello.requestID = 1
            hello.clientHello = .init()
            hello.clientHello.supportedProtocolVersions = IMProtocolVersion.supportedVersions.sorted().map(UInt32.init)
            hello.clientHello.supportedCapabilityProfiles = Array(supportedCapabilityProfiles).sorted()
            hello.clientHello.deviceID = deviceBytes
            hello.clientHello.supportedFrameCompressions = [.zlib]
            hello.clientHello.supportsAuthorPresentationDelta = supportsAuthorPresentationDelta
            hello.clientHello.supportsMessageSendOperations = true
            let helloResponse = try await sendBootstrap(hello, version: 0, generation: generation)
            guard case .serverHello(let serverHello)? = helloResponse.body,
                  let version = UInt8(exactly: serverHello.selectedProtocolVersion),
                  IMProtocolVersion.supportedVersions.contains(version),
                  supportedCapabilityProfiles.contains(serverHello.selectedCapabilityProfile)
            else { throw TLSFrameConnectionError.unsupportedVersion }
            try requireGeneration(generation)
            switch serverHello.selectedFrameCompression {
            case .unspecified:
                negotiatedFrameCompression = nil
            case .zlib:
                negotiatedFrameCompression = .zlib
            case .UNRECOGNIZED:
                throw TLSFrameConnectionError.unsupportedCompression
            }

            let authorStreamID: UUID?
            if serverHello.authorPresentationStreamID.isEmpty {
                authorStreamID = nil
            } else {
                guard supportsAuthorPresentationDelta, version >= 31,
                      let streamID = try? UUID(wireBytes: serverHello.authorPresentationStreamID) else {
                    throw TLSFrameConnectionError.invalidHandshake
                }
                authorStreamID = streamID
            }

            var authenticate = IMEnvelope()
            authenticate.requestID = 2
            authenticate.protocolVersion = UInt32(version)
            authenticate.authenticate = .init()
            authenticate.authenticate.accessToken = accessToken
            authenticate.authenticate.deviceID = deviceBytes
            // Registration cannot publish before this connection's local ceiling is read.
            authenticate.authenticate.presencePublicationSuppressed = true
            let authenticated = try await sendBootstrap(authenticate, version: version, generation: generation)
            guard case .authenticated(let response)? = authenticated.body,
                  response.deviceID == deviceBytes,
                  response.selectedCapabilityProfile == serverHello.selectedCapabilityProfile,
                  response.selectedFrameCompression == serverHello.selectedFrameCompression,
                  response.authorPresentationStreamID == serverHello.authorPresentationStreamID,
                  let userID = try? UserID(wireBytes: response.userID)
            else { throw TLSFrameConnectionError.invalidHandshake }
            try requireGeneration(generation)
            try serverTime.observe(milliseconds: serverHello.serverTimeMs)
            authenticatedVersion = version
            if version >= 45, serverHello.supportsMessageSendOperations,
               response.supportsMessageSendOperations,
               serverHello.maximumMessageSendPayloadBytes == response.maximumMessageSendPayloadBytes,
               let payloadLimit = Int(exactly: response.maximumMessageSendPayloadBytes), payloadLimit > 0 {
                messageSendReadiness = .init(generation: generation, accountID: userID, deviceID: deviceID,
                    protocolVersion: version, maximumPayloadBytes: min(payloadLimit, limits.maximumMessageSendPayloadBytes))
            }
            if let authorStreamID {
                guard userID.uuidValue != nil, deviceID.uuidValue != nil else { throw TLSFrameConnectionError.invalidHandshake }
                authorPresentationInbox = .init(streamID: authorStreamID, actorUserID: userID, deviceID: deviceID)
            }
            guard let connection else { throw TLSFrameConnectionError.connectionClosed }
            startReader(connection, generation: generation)
            // Authentication completes with safe suppressed presence. The account
            // policy loop owns publication; no bootstrap task can race it.
            return .init(
                userID: userID,
                deviceID: deviceID,
                protocolVersion: version,
                capabilityProfile: response.selectedCapabilityProfile,
                frameCompression: negotiatedFrameCompression,
                connectionID: generation,
                authorPresentationStreamID: authorStreamID
            )
        } catch {
            closeTransport(error: error, expectedGeneration: generation)
            throw error
        }
    }

    /// 要求已认证且帧版本匹配后发送关联请求；请求预算、取消及超时由内部关联流程处理，失败通过错误报告。
    public func request(_ frame: Frame) async throws -> Frame {
        if let requiredGeneration = MessageSendConnectionScope.generation,
           connectionID != requiredGeneration {
            throw MessageSendTransportError.unavailableBeforeSubmission
        }
        guard let version = authenticatedVersion, frame.version == version else { throw TLSFrameConnectionError.notConnected }
        let envelope = try ProtobufFrameCodec.decode(frame, maximumMessageDepth: maximumProtobufMessageDepth,
            compression: negotiatedFrameCompression)
        guard let body = envelope.body else { throw TLSFrameConnectionError.unexpectedResponse }
        return try await request(frame, policy: TCPFramePolicy.policy(for: body))
    }

    /// 要求已认证且帧版本匹配后按已计算策略发送关联请求，避免对刚编码的出站帧重复解码。
    public func request(_ frame: Frame, policy: TCPFramePolicy) async throws -> Frame {
        if let requiredGeneration = MessageSendConnectionScope.generation,
           connectionID != requiredGeneration {
            throw MessageSendTransportError.unavailableBeforeSubmission
        }
        guard let version = authenticatedVersion, frame.version == version else { throw TLSFrameConnectionError.notConnected }
        let context = try policy.context(service: workService, scoped: NetworkWorkScope.context)
        guard let workScheduler else { return try await sendAndAwaitResponse(frame) }
        let generation = connectionID
        let admissionDeadline = min(SyncRequestScope.deadline ?? .now.advanced(by: requestTimeout),
                                    .now.advanced(by: requestTimeout))
        guard admissionDeadline > .now else { throw TLSFrameConnectionError.requestTimedOut }
        let permit = try await workScheduler.acquire(context, deadline: admissionDeadline)
        do {
            guard connectionID == generation else {
                if MessageSendConnectionScope.generation != nil {
                    throw MessageSendTransportError.unavailableBeforeSubmission
                }
                throw TLSFrameConnectionError.connectionClosed
            }
            let response = try await sendAndAwaitResponse(frame, holdsAdmission: true)
            _ = await workScheduler.release(permit)
            try Task.checkCancellation()
            return response
        } catch {
            _ = await workScheduler.release(permit)
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    public func negotiatedProtocolVersion() async -> UInt8? { authenticatedVersion }
    public func authenticatedConnectionID() async -> UUID? { authenticatedVersion == nil ? nil : connectionID }

    public func messageSendSession() -> MessageSendRealtimeReadiness? {
        guard connection != nil, authenticatedVersion != nil else { return nil }
        return messageSendReadiness
    }

    public func requireMessageSendSession(_ witness: MessageSendRealtimeReadiness) throws {
        guard messageSendReadiness == witness, connectionID == witness.generation,
              authenticatedVersion == witness.protocolVersion, connection != nil else {
            throw MessageSendTransportError.unavailableBeforeSubmission
        }
    }

    public func beginAuthorPresentationView(messageRoomIDs: [RoomID]) throws -> AuthorPresentationView {
        try Task.checkCancellation()
        try requireAuthorPresentationConnection()
        guard let view = try authorPresentationInbox?.begin(messageRoomIDs: messageRoomIDs) else { throw TLSFrameConnectionError.notConnected }
        authorPresentationWaiter?.resume(throwing: ProfilePresentationError.inactive)
        authorPresentationWaiter = nil
        return view
    }

    public func endAuthorPresentationView(_ view: AuthorPresentationView) {
        guard authorPresentationInbox?.view == view else { return }
        authorPresentationInbox?.end(view)
        authorPresentationWaiter?.resume(throwing: ProfilePresentationError.inactive)
        authorPresentationWaiter = nil
    }

    public func nextAuthorPresentationDelta(for view: AuthorPresentationView) async throws -> ReceivedAuthorPresentationDelta {
        try Task.checkCancellation()
        try requireAuthorPresentationConnection()
        guard authorPresentationInbox != nil else { throw TLSFrameConnectionError.notConnected }
        if let value = try authorPresentationInbox?.next(for: view) { return value }
        let id = UUID(), generation = connectionID
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                guard authorPresentationWaiter == nil else {
                    continuation.resume(throwing: TLSFrameConnectionError.concurrentAvailabilityConsumer); return
                }
                authorPresentationWaiter = .init(id: id, continuation: continuation)
            }
        }, onCancel: { Task { await self.cancelAuthorPresentationWait(id: id, generation: generation) } })
    }

    private func requireAuthorPresentationConnection() throws {
        if let expected = ConnectionRequestScope.connectionID, expected != connectionID {
            throw TLSFrameConnectionError.connectionClosed
        }
        guard authenticatedVersion != nil, connection != nil else { throw TLSFrameConnectionError.notConnected }
    }

    private func cancelAuthorPresentationWait(id: UUID, generation: UUID?) {
        guard connectionID == generation, authorPresentationWaiter?.id == id else { return }
        authorPresentationWaiter?.resume(throwing: CancellationError()); authorPresentationWaiter = nil
    }

    /// 等待用户同步提示，优先消费已合并的缓存并清空该缓存。
    ///
    /// - Returns: 当前连接的下一次提示或事件，不代表可靠投影已经更新。
    /// - Throws: 已取消、任务绑定的连接代际不匹配、未连接或同类已有等待者时抛出错误。
    ///
    /// 没有缓存时登记一个带身份与代际的等待者；取消只移除匹配的等待，不断开整个连接。
    /// 单消费者检查发生在登记等待时，调用方仍需保持只有一个长期消费循环。
    public func nextAvailabilityHint() async throws -> SyncAvailabilityHint {
        try Task.checkCancellation()
        if let expected = ConnectionRequestScope.connectionID, expected != connectionID {
            throw TLSFrameConnectionError.connectionClosed
        }
        guard authenticatedVersion != nil, connection != nil else { throw TLSFrameConnectionError.notConnected }
        if let pendingAvailabilityHint {
            self.pendingAvailabilityHint = nil
            return pendingAvailabilityHint
        }
        let waiterID = UUID()
        let generation = connectionID
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                guard availabilityWaiter == nil else {
                    continuation.resume(throwing: TLSFrameConnectionError.concurrentAvailabilityConsumer)
                    return
                }
                availabilityWaiter = .init(id: waiterID, continuation: continuation)
            }
        }, onCancel: {
            Task { await self.cancelAvailabilityWait(id: waiterID, generation: generation) }
        })
    }

    /// 等待临时活动事件，优先从有界队列头部取出最早尚未消费的一项。
    ///
    /// - Returns: 当前连接的下一次提示或事件，不代表可靠投影已经更新。
    /// - Throws: 已取消、任务绑定的连接代际不匹配、未连接或同类已有等待者时抛出错误。
    ///
    /// 没有缓存时登记一个带身份与代际的等待者；取消只移除匹配的等待，不断开整个连接。
    /// 单消费者检查发生在登记等待时，调用方仍需保持只有一个长期消费循环。
    public func nextLiveActivityEvent() async throws -> LiveActivityEvent {
        try Task.checkCancellation()
        if let expected = ConnectionRequestScope.connectionID, expected != connectionID {
            throw TLSFrameConnectionError.connectionClosed
        }
        guard authenticatedVersion != nil, connection != nil else { throw TLSFrameConnectionError.notConnected }
        if !pendingLiveActivityEvents.isEmpty { return pendingLiveActivityEvents.removeFirst() }
        let waiterID = UUID()
        let generation = connectionID
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                guard liveActivityWaiter == nil else {
                    continuation.resume(throwing: TLSFrameConnectionError.concurrentAvailabilityConsumer)
                    return
                }
                liveActivityWaiter = .init(id: waiterID, continuation: continuation)
            }
        }, onCancel: {
            Task { await self.cancelLiveActivityWait(id: waiterID, generation: generation) }
        })
    }

    /// 等待房间事件提示，优先消费已合并的房间缓存并清空该缓存。
    ///
    /// - Returns: 当前连接的下一次提示或事件，不代表可靠投影已经更新。
    /// - Throws: 已取消、任务绑定的连接代际不匹配、未连接或同类已有等待者时抛出错误。
    ///
    /// 没有缓存时登记一个带身份与代际的等待者；取消只移除匹配的等待，不断开整个连接。
    /// 单消费者检查发生在登记等待时，调用方仍需保持只有一个长期消费循环。
    public func nextGroupEventAvailabilityHint() async throws -> GroupEventAvailabilityHint {
        try Task.checkCancellation()
        if let expected = ConnectionRequestScope.connectionID, expected != connectionID {
            throw TLSFrameConnectionError.connectionClosed
        }
        guard authenticatedVersion != nil, connection != nil else { throw TLSFrameConnectionError.notConnected }
        if let hint = roomEventInbox.next() { return hint }
        let waiterID = UUID()
        let generation = connectionID
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                guard groupEventAvailabilityWaiter == nil else {
                    continuation.resume(throwing: TLSFrameConnectionError.concurrentAvailabilityConsumer)
                    return
                }
                groupEventAvailabilityWaiter = .init(id: waiterID, continuation: continuation)
            }
        }, onCancel: {
            Task { await self.cancelGroupEventAvailabilityWait(id: waiterID, generation: generation) }
        })
    }

    public func nextAccountRoomChange() async throws -> AccountRoomChange {
        try Task.checkCancellation()
        if let expected = ConnectionRequestScope.connectionID, expected != connectionID {
            throw TLSFrameConnectionError.connectionClosed
        }
        guard authenticatedVersion != nil, connection != nil else { throw TLSFrameConnectionError.notConnected }
        guard accountRoomInbox.epoch != nil else { throw AccountRoomChangeError.notStarted }
        guard accountRoomWaiter == nil else { throw TLSFrameConnectionError.concurrentAvailabilityConsumer }
        if let value = accountRoomInbox.next() { return value }
        let id = UUID()
        let generation = connectionID
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                accountRoomWaiter = .init(id: id, continuation: continuation)
            }
        }, onCancel: {
            Task { await self.cancelAccountRoomWait(id: id, generation: generation) }
        })
    }

    private func cancelAccountRoomWait(id: UUID, generation: UUID?) {
        guard connectionID == generation, accountRoomWaiter?.id == id else { return }
        let waiter = accountRoomWaiter
        accountRoomWaiter = nil
        waiter?.resume(throwing: CancellationError())
    }

    private func deliverAccountRoomChange() {
        guard let waiter = accountRoomWaiter, let value = accountRoomInbox.next() else { return }
        accountRoomWaiter = nil
        waiter.resume(returning: value)
    }

    /// 先分离连接状态并请求取消，再等待捕获的读取与发送任务退出。
    ///
    /// 等待在清理函数之外进行，避免读取任务因失败关闭连接时等待自己。分离后新连接可以开始，
    /// 本次等待仅针对断开时捕获的旧任务，不等待后来创建的任务，也不删除凭证或本地数据。
    public func disconnect() async {
        let reader = readerTask
        let sends = responseWaiters.values.map(\.sendTask)
        closeTransport(error: TLSFrameConnectionError.connectionClosed)
        // State is already detached. Drain outside closeTransport so a reader
        // failure never waits for its own task and a replacement may proceed.
        await reader?.value
        for send in sends { await send.value }
    }

    /// 检查任务取消与连接代际，只有同代且仍有底层连接才允许继续；否则抛出连接关闭错误。
    private func requireGeneration(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard connectionID == generation, connection != nil else { throw TLSFrameConnectionError.connectionClosed }
    }

    /// 建立独立接收缓冲并启动字节连接，与超时任务竞争。
    ///
    /// 超时或调用取消会取消底层连接，以使 continuation 等待退出。任务组返回后再次核对代际，
    /// 不能把旧连接的成功回调当作当前连接已就绪。
    private func connect(generation: UUID) async throws {
        try Task.checkCancellation()
        let connection = connectionFactory()
        self.connection = connection
        connectionID = generation
        inboundState = .init(generation: generation, limits: limits)
        try await withTaskCancellationHandler(operation: {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await connection.start() }
                group.addTask { [requestTimeout] in
                    try await Task.sleep(for: requestTimeout)
                    connection.cancel()
                    throw TLSFrameConnectionError.requestTimedOut
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        }, onCancel: { connection.cancel() })
        try requireGeneration(generation)
    }

    /// 只有认证请求的明确凭据拒绝是终止性认证失败；其他握手错误保留服务端分类。
    private func sendBootstrap(_ envelope: IMEnvelope, version: UInt8, generation: UUID) async throws -> IMEnvelope {
        let response = try await exchangeBootstrap(try ProtobufFrameCodec.encode(envelope, frameVersion: version), generation: generation)
        let decoded = try ProtobufFrameCodec.decode(response, maximumMessageDepth: maximumProtobufMessageDepth)
        guard decoded.requestID == envelope.requestID else { throw TLSFrameConnectionError.unexpectedResponse }
        if case .error(let error) = decoded.body {
            if case .authenticate = envelope.body, error.code == "UNAUTHENTICATED", !error.retryable {
                throw TLSFrameConnectionError.authenticationFailed
            }
            throw RealtimeTransportError.server(code: error.code, retryable: error.retryable,
                retryAfterSeconds: error.retryAfterSeconds, currentRevision: nil)
        }
        return decoded
    }

    /// 执行带独立超时的单次握手交换；超时先按代际关闭底层连接以唤醒挂起读取，再传播错误。
    private func exchangeBootstrap(_ frame: Frame, generation: UUID) async throws -> Frame {
        do {
            return try await withThrowingTaskGroup(of: Frame.self) { group in
                group.addTask { [self] in
                    try await exchangeBootstrapWithoutDeadline(frame, generation: generation)
                }
                group.addTask { [requestTimeout, weak self] in
                    try await Task.sleep(for: requestTimeout)
                    // `nextFrame` is continuation-based. Closing transport
                    // is what makes its pending receive complete promptly.
                    await self?.closeTransport(error: TLSFrameConnectionError.requestTimedOut, expectedGeneration: generation)
                    throw TLSFrameConnectionError.requestTimedOut
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else {
                    throw TLSFrameConnectionError.connectionFailed
                }
                return result
            }
        } catch let error as TLSFrameConnectionError where error == .requestTimedOut {
            closeTransport(error: error, expectedGeneration: generation)
            throw error
        }
    }

    /// 发送并读取本次握手响应，跨发送和读取检查代际；只接受无标志且请求号匹配的帧，不把其他帧当作异步通知。
    private func exchangeBootstrapWithoutDeadline(_ frame: Frame, generation: UUID) async throws -> Frame {
        guard let connection else { throw TLSFrameConnectionError.notConnected }
        try requireGeneration(generation)
        try await send(frame, on: connection)
        try requireGeneration(generation)
        while true {
            let response = try await nextFrame(connection: connection, generation: generation)
            guard response.flags.isEmpty else { throw TLSFrameConnectionError.unsupportedFrameFlags }
            if response.requestID == frame.requestID { return response }
            throw TLSFrameConnectionError.unexpectedResponse
        }
    }

    /// 为已认证请求建立关联槽位、发送任务和独立超时任务。
    ///
    /// 检查任务绑定的连接代际、非零且未占用请求号及容量预算，登记后等待响应。
    /// 调用者取消只结束其等待，发送任务、请求号与容量仍保留到响应返回或连接关闭，避免晚到响应误配新请求。
    /// 请求发送失败或超时会关闭整条同代连接，而不是只回收单个请求号。
    private func sendAndAwaitResponse(_ frame: Frame, holdsAdmission: Bool = false) async throws -> Frame {
        guard let connection, let generation = connectionID else { throw TLSFrameConnectionError.notConnected }
        if let expected = ConnectionRequestScope.connectionID, expected != generation {
            throw TLSFrameConnectionError.connectionClosed
        }
        try Task.checkCancellation()
        let requestDeadline = SyncRequestScope.deadline
        if let requestDeadline, requestDeadline <= .now { throw TLSFrameConnectionError.requestTimedOut }
        let bytes = try FrameCodec.encode(frame, limits: limits)
        if frame.command == .authorPresentationInterests {
            let interests = try ProtobufFrameCodec.decode(frame).authorPresentationInterests
            guard let view = authorPresentationInbox?.view, view.renewBy > .now,
                  (try? UUID(wireBytes: interests.streamID)) == view.streamID,
                  (try? UUID(wireBytes: interests.viewID)) == view.viewID else {
                throw TLSFrameConnectionError.unexpectedResponse
            }
        }
        if frame.command == .authorPresentationReceipt {
            let receipt = try ProtobufFrameCodec.decode(frame).authorPresentationReceipt
            guard let view = authorPresentationInbox?.view, view.renewBy > .now,
                  (try? UUID(wireBytes: receipt.streamID)) == view.streamID,
                  (try? UUID(wireBytes: receipt.viewID)) == view.viewID else {
                throw TLSFrameConnectionError.unexpectedResponse
            }
        }
        if frame.command == .authorPresentationEnd {
            let ending = try ProtobufFrameCodec.decode(frame).authorPresentationEnd
            guard let inbox = authorPresentationInbox,
                  (try? UUID(wireBytes: ending.streamID)) == inbox.streamID,
                  let endingViewID = try? UUID(wireBytes: ending.viewID) else {
                throw TLSFrameConnectionError.unexpectedResponse
            }
            // Cancellation can release the subscribe caller before its socket
            // write completes. Retain that operation and order cleanup after it,
            // so the old subscribe cannot arrive after its matching stop.
            let sends = responseWaiters.values.filter {
                $0.authorView?.viewID == endingViewID
                    && $0.authorView?.streamID == inbox.streamID
            }.map(\.sendTask)
            for send in sends { await send.value }
            try requireGeneration(generation)
            try Task.checkCancellation()
        }
        var authorView: AuthorPresentationView?
        if frame.command == .authorPresentationStart {
            let envelope = try ProtobufFrameCodec.decode(frame)
            guard let inbox = authorPresentationInbox else { throw TLSFrameConnectionError.unexpectedResponse }
            authorView = try inbox.requestedView(envelope.authorPresentationStart)
        }
        let id = UUID()
        var ownedSend: Task<Void, Never>?
        let result: Result<Frame, any Error>
        do {
        result = .success(try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                guard responseWaiters[frame.requestID] == nil, frame.requestID != 0 else {
                    continuation.resume(throwing: TLSFrameConnectionError.unexpectedResponse)
                    return
                }
                guard responseWaiters.count < maximumPendingRequests else {
                    continuation.resume(throwing: TLSFrameConnectionError.tooManyPendingRequests)
                    return
                }
                if let requestDeadline, requestDeadline <= .now {
                    continuation.resume(throwing: TLSFrameConnectionError.requestTimedOut); return
                }
                let deadline = Task { [weak self, requestTimeout] in
                    do {
                        if let requestDeadline {
                            try await ContinuousClock().sleep(until: min(requestDeadline, .now.advanced(by: requestTimeout)))
                        } else { try await Task.sleep(for: requestTimeout) }
                    } catch { return }
                    await self?.expireRequest(frame.requestID, id: id, generation: generation)
                }
                let sendTask = Task { [weak self] in
                    do {
                        if let requestDeadline, requestDeadline <= .now { throw TLSFrameConnectionError.requestTimedOut }
                        try await connection.send(bytes)
                    } catch { await self?.failRequest(frame.requestID, id: id, generation: generation) }
                }
                ownedSend = sendTask
                responseWaiters[frame.requestID] = .init(id: id, command: frame.command, authorView: authorView, continuation: continuation, deadline: deadline, sendTask: sendTask, holdsAdmission: holdsAdmission)
            }
        }, onCancel: {
            Task { await self.cancelRequest(frame.requestID, id: id, generation: generation) }
        }))
        } catch { result = .failure(error) }
        if holdsAdmission { await ownedSend?.value }
        return try result.get()
    }

    /// 编码并发送握手帧；调用取消时取消底层连接，以结束网络回调等待。此路径不创建已认证请求关联槽位。
    private func send(_ frame: Frame, on connection: any TLSByteConnection) async throws {
        let bytes = try FrameCodec.encode(frame, limits: limits)
        try await withTaskCancellationHandler(operation: {
            try await connection.send(bytes)
        }, onCancel: { connection.cancel() })
    }

    /// 取消旧读取任务并启动绑定指定连接代际的新读取循环；不在此等待旧任务完全退出。
    private func startReader(_ connection: any TLSByteConnection, generation: UUID) {
        readerTask?.cancel()
        readerTask = Task { await receiveLoop(connection: connection, generation: generation) }
    }

    /// 持续提取并分派同代入站帧。
    ///
    /// 取消错误由显式断开路径完成等待者清理；其他读取或分派错误统一按 connectionClosed 关闭对应代际。
    /// 旧循环不能清除后来替换的连接。
    private func receiveLoop(connection: any TLSByteConnection, generation: UUID) async {
        do {
            while !Task.isCancelled {
                let frame = try await nextFrame(connection: connection, generation: generation)
                try requireGeneration(generation)
                try acceptInbound(frame)
            }
        } catch is CancellationError {
            // Explicit disconnect owns continuation completion.
        } catch {
            closeTransport(error: TLSFrameConnectionError.connectionClosed, expectedGeneration: generation)
        }
    }

    /// 按请求号区分通知与关联响应并交付等待者。
    ///
    /// 零请求号只允许无标志通知，支持用户同步、房间事件、在线和输入状态；未知消息体抛出错误。
    /// 用户同步提示保留较高水位，房间提示使用有界合并，活动事件使用有限缓冲。
    /// 非零请求号要求已有关联项，移除后取消其发送和期限任务；已取消调用者的晚到响应只负责释放占位。
    /// 此时压缩标志已由前面的规范化步骤处理，请求号绑定标志留给上层 protobuf 解码验证。
    public func realtimeCoverageChanges() -> AsyncStream<RealtimeCoverageState> {
        coverageContinuation?.finish()
        let pair = AsyncStream<RealtimeCoverageState>.makeStream(bufferingPolicy: .bufferingNewest(256))
        coverageContinuation = pair.continuation
        for state in coverageStates.values.sorted(by: { $0.revision < $1.revision }) {
            pair.continuation.yield(state)
        }
        return pair.stream
    }

    public func roomProgressScope() -> RealtimeCoverageState? {
        coverageStates.values.first { $0.scope == .room && $0.subscriptionInstalled && $0.connectionGeneration == connectionID }
    }

    public func acceptRoomProgressHead(roomID: String, scopeGeneration: UInt64, highWatermark: UInt64,
                                       connectionID expectedConnection: UUID) throws {
        guard connectionID == expectedConnection,
              let scope = roomProgressScope(), scope.scopeID.lowercased() == roomID.lowercased(),
              scope.scopeGeneration == scopeGeneration else { return }
        let value = GroupEventAvailabilityHint(roomID: try .init(roomID), highWatermark: highWatermark)
        if let waiter = groupEventAvailabilityWaiter {
            groupEventAvailabilityWaiter = nil
            waiter.resume(returning: value)
        } else {
            try roomEventInbox.offer(value)
        }
    }

    private func acceptInbound(_ frame: Frame) throws {
        if frame.requestID == 0 {
            guard frame.flags.isEmpty else {
                throw TLSFrameConnectionError.unsupportedFrameFlags
            }
            let envelope = try ProtobufFrameCodec.decode(frame, maximumMessageDepth: maximumProtobufMessageDepth)
            switch envelope.body {
            case .realtimeCoverage(let wire):
                guard let generation = connectionID else { throw TLSFrameConnectionError.notConnected }
                let state = try RealtimeCoverageState(wire: wire, generation: generation)
                guard state.revision > (coverageRevisions[state.scope] ?? 0),
                      state.scopeGeneration >= (coverageScopeGenerations[state.scope] ?? 0),
                      state.status == .ended || state.scopeGeneration > (coverageEndedGenerations[state.scope] ?? 0) else { return }
                if let installed = coverageStates[state.key], installed.subscriptionInstalled,
                   state.subscriptionInstalled, installed.scopeGeneration == state.scopeGeneration,
                   installed.connectionEpoch == state.connectionEpoch,
                   installed.baselineHead != state.baselineHead {
                    // A later H belongs in availability hints. It cannot redefine
                    // the installation fence of an unchanged subscription epoch.
                    throw TLSFrameConnectionError.unexpectedResponse
                }
                coverageRevisions[state.scope] = state.revision
                coverageScopeGenerations[state.scope] = state.scopeGeneration
                // One active scope of each kind. End retains only bounded revision
                // fences; a late Ready cannot resurrect a cancelled subscription.
                coverageStates = coverageStates.filter { $0.value.scope != state.scope }
                if state.status == .ended { coverageEndedGenerations[state.scope] = state.scopeGeneration }
                else { coverageStates[state.key] = state }
                coverageContinuation?.yield(state)
            case .authorPresentationDelta(let delta):
                guard authorPresentationInbox != nil,
                      frame.payload.count <= AuthorPresentationDelta.maximumFrameBytes - Frame.headerLength else {
                    throw TLSFrameConnectionError.unexpectedResponse
                }
                try authorPresentationInbox?.accept(delta, byteCount: frame.payload.count)
                if let waiter = authorPresentationWaiter, let view = authorPresentationInbox?.view {
                    do {
                        if let value = try authorPresentationInbox?.next(for: view) {
                            authorPresentationWaiter = nil; waiter.resume(returning: value)
                        }
                    } catch ProfilePresentationError.inactive {
                        endAuthorPresentationView(view)
                    }
                }
            case .syncAvailable(let hint):
                let value = SyncAvailabilityHint(eventID: hint.eventID, highWatermark: hint.highWatermark)
                if let availabilityWaiter {
                    self.availabilityWaiter = nil
                    availabilityWaiter.resume(returning: value)
                } else if pendingAvailabilityHint == nil || value.highWatermark >= pendingAvailabilityHint!.highWatermark {
                    pendingAvailabilityHint = value
                }
            case .groupEventAvailable(let hint):
                guard let roomID = try? RoomID(wireBytes: hint.roomID) else {
                    throw TLSFrameConnectionError.unexpectedResponse
                }
                let value = GroupEventAvailabilityHint(
                    roomID: roomID,
                    highWatermark: hint.highWatermark,
                    liveEvents: Self.liveGroupEvents(from: hint)
                )
                if testRoomNotificationInterceptor?(value.roomID.rawValue, value.highWatermark, value.liveEvents.count) == true { return }
                if let groupEventAvailabilityWaiter {
                    self.groupEventAvailabilityWaiter = nil
                    groupEventAvailabilityWaiter.resume(returning: value)
                } else {
                    try roomEventInbox.offer(value)
                }
            case .accountRoomResyncRequired(let reset):
                try accountRoomInbox.accept(reset)
                deliverAccountRoomChange()
            case .presenceChanged(let state):
                guard let roomID = try? RoomID(wireBytes: state.roomID),
                      let targetUserID = try? UserID(wireBytes: state.targetUserID) else {
                    throw TLSFrameConnectionError.unexpectedResponse
                }
                let value = LiveActivityEvent.presence(.init(roomID: roomID, targetUserID: targetUserID, isOnline: state.isOnline, expiresAt: Date(timeIntervalSince1970: TimeInterval(state.expiresAtMs) / 1_000)))
                acceptLiveActivityEvent(value)
            case .typingStateChanged(let state):
                guard let roomID = try? RoomID(wireBytes: state.roomID),
                      let userID = try? UserID(wireBytes: state.userID) else {
                    throw TLSFrameConnectionError.unexpectedResponse
                }
                let value = LiveActivityEvent.typing(.init(roomID: roomID, userID: userID, isTyping: state.isTyping, expiresAt: Date(timeIntervalSince1970: TimeInterval(state.expiresAtMs) / 1_000)))
                acceptLiveActivityEvent(value)
            default:
                throw TLSFrameConnectionError.unexpectedResponse
            }
            return
        }
        guard frame.flags.isEmpty || frame.flags == [.headerBoundRequestID] else {
            throw TLSFrameConnectionError.unsupportedFrameFlags
        }
        guard let waiter = responseWaiters[frame.requestID] else {
            throw TLSFrameConnectionError.unexpectedResponse
        }
        if waiter.command == .heartbeat {
            let envelope = try ProtobufFrameCodec.decode(frame, maximumMessageDepth: maximumProtobufMessageDepth)
            if case .heartbeatAck(let ack)? = envelope.body {
                try serverTime.observe(milliseconds: ack.serverTimeMs)
            }
        }
        if waiter.command == .authorPresentationStart {
            let envelope = try ProtobufFrameCodec.decode(frame, maximumMessageDepth: maximumProtobufMessageDepth)
            switch envelope.body {
            case .authorPresentationStarted(let response):
                guard let view = waiter.authorView else { throw TLSFrameConnectionError.unexpectedResponse }
                // Install before a delta coalesced in this same socket read.
                if waiter.continuation != nil && !waiter.callerCancelled { try authorPresentationInbox?.confirm(view, response: response) }
            case .error:
                if let view = waiter.authorView { endAuthorPresentationView(view) }
            default: throw TLSFrameConnectionError.unexpectedResponse
            }
        }
        if waiter.command == .accountRoomChangesStart {
            let envelope = try ProtobufFrameCodec.decode(frame, maximumMessageDepth: maximumProtobufMessageDepth)
            switch envelope.body {
            case .accountRoomChangesReady(let ready):
                // Install before resuming the caller: the next frame may already
                // be buffered in this same read, ahead of its consumer task.
                guard waiter.continuation != nil && !waiter.callerCancelled else { throw TLSFrameConnectionError.connectionClosed }
                try accountRoomInbox.begin(epoch: ready.connectionEpoch)
            case .error: break
            default: throw TLSFrameConnectionError.unexpectedResponse
            }
        }
        responseWaiters.removeValue(forKey: frame.requestID)
        waiter.deadline.cancel()
        waiter.sendTask.cancel()
        waiter.continuation?.resume(returning: frame)
    }

    /// 从可选加速载荷提取连续事件批次，失败时返回空数组而不使连接报错。
    ///
    /// 群批量字段要求所有事件可构造、相邻序列连续且尾序列不超过提示高水位。
    /// 没有批量字段时读取私聊单事件字段，要求其序列不超过提示高水位。
    /// 无效加速内容降级为普通唤醒，由可靠日志补拉恢复。
    static func liveGroupEvents(from hint: IMGroupEventAvailable) -> [ClientGroupEvent] {
        if !hint.liveEvents.isEmpty {
            let events = hint.liveEvents.compactMap(Self.liveGroupEvent(from:))
            guard events.count == hint.liveEvents.count,
                  events.count <= GroupEventLogLimits.maximumPageSize,
                  (events.last?.roomSequence ?? 0) <= hint.highWatermark,
                  events.reduce(0, { $0 + $1.payload.count + 128 }) <= GroupEventAvailabilityHint.maximumLiveBytes,
                  zip(events, events.dropFirst()).allSatisfy({
                      $1.roomSequence == $0.roomSequence + 1
                  })
            else { return [] }
            return events
        }
        guard hint.hasSingleEvent,
              hint.singleEvent.roomSequence <= hint.highWatermark,
              let single = Self.liveGroupEvent(from: hint.singleEvent),
              single.payload.count + 128 <= GroupEventAvailabilityHint.maximumLiveBytes
        else { return [] }
        return [single]
    }

    /// 把单个 protobuf 群事件转换为加速事件快照（序列化为确定性二进制载荷）；不执行存储投影。
    private static func liveGroupEvent(from event: IMGroupEvent) -> ClientGroupEvent? {
        guard event.roomSequence > 0,
              event.hasPayload,
              let sourceEventID = try? EventID(wireBytes: event.sourceEventID),
              let projectionKind = event.payload.projectionKind,
              let payloadBytes = try? event.payload.serializedDeterministicData(),
              !payloadBytes.isEmpty
        else { return nil }
        return try? .init(
            sourceEventID: sourceEventID,
            roomSequence: event.roomSequence,
            projectionKind: projectionKind,
            payload: payloadBytes
        )
    }

    /// 仅当请求内部身份与连接代际仍匹配时，把发送失败升级为整连接失败并结束等待者。
    private func failRequest(_ requestID: UInt64, id: UUID, generation: UUID) {
        guard connectionID == generation, responseWaiters[requestID]?.id == id else { return }
        closeTransport(error: TLSFrameConnectionError.connectionFailed, expectedGeneration: generation)
    }

    /// 请求超时后关闭同代连接，包括调用者已取消但仍在线上的请求。
    ///
    /// 不能在旧响应仍可能到达的同一字节流上回收超时请求号。
    private func expireRequest(_ requestID: UInt64, id: UUID, generation: UUID) {
        guard connectionID == generation, responseWaiters[requestID]?.id == id else { return }
        timedOutCommand = responseWaiters[requestID]?.command
        // Includes cancelledOnWire entries. Never recycle an expired request
        // ID while the same stream can still deliver its old response.
        closeTransport(error: TLSFrameConnectionError.requestTimedOut, expectedGeneration: generation)
    }

    /// 以取消错误恢复匹配请求的调用者，并将 continuation 清空。
    ///
    /// 不删除关联项、不取消发送任务或期限，不立即释放在途容量；晚到响应或连接关闭负责最终清理。
    private func cancelRequest(_ requestID: UInt64, id: UUID, generation: UUID) {
        guard connectionID == generation, responseWaiters[requestID]?.id == id else { return }
        // Scheduled physical work retains its continuation until response/timeout/close.
        // The caller is cancelled, but releasing admission before the on-wire attempt drains
        // would allow another attempt to exceed the physical concurrency budget.
        if responseWaiters[requestID]?.holdsAdmission == true {
            responseWaiters[requestID]?.callerCancelled = true
            if let view = responseWaiters[requestID]?.authorView { endAuthorPresentationView(view) }
            return
        }
        let continuation = responseWaiters[requestID]?.continuation
        responseWaiters[requestID]?.continuation = nil
        if let view = responseWaiters[requestID]?.authorView { endAuthorPresentationView(view) }
        continuation?.resume(throwing: CancellationError())
    }

    /// 仅取消指定连接代际和身份的用户同步提示等待，不影响其他消费者或新连接。
    private func cancelAvailabilityWait(id: UUID, generation: UUID?) {
        guard connectionID == generation, availabilityWaiter?.id == id else { return }
        availabilityWaiter?.resume(throwing: CancellationError())
        availabilityWaiter = nil
    }

    /// 仅取消指定连接代际和身份的房间提示等待。
    private func cancelGroupEventAvailabilityWait(id: UUID, generation: UUID?) {
        guard connectionID == generation, groupEventAvailabilityWaiter?.id == id else { return }
        groupEventAvailabilityWaiter?.resume(throwing: CancellationError())
        groupEventAvailabilityWaiter = nil
    }

    /// 仅取消指定连接代际和身份的活动事件等待。
    private func cancelLiveActivityWait(id: UUID, generation: UUID?) {
        guard connectionID == generation, liveActivityWaiter?.id == id else { return }
        liveActivityWaiter?.resume(throwing: CancellationError())
        liveActivityWaiter = nil
    }

    /// 优先直接恢复活动事件等待者，否则追加到最多 16 项的缓冲；超限丢弃最旧项，体现活动提示可丢失语义。
    private func acceptLiveActivityEvent(_ event: LiveActivityEvent) {
        if let liveActivityWaiter {
            self.liveActivityWaiter = nil
            liveActivityWaiter.resume(returning: event)
        } else {
            pendingLiveActivityEvents.append(event)
            if pendingLiveActivityEvents.count > 16 { pendingLiveActivityEvents.removeFirst(pendingLiveActivityEvents.count - 16) }
        }
    }

    /// 按可选预期代际断开状态、取消任务并恢复所有等待者。
    ///
    /// 先清空连接代际再取消 socket，防止旧工作影响替换连接；清除认证、压缩和提示缓冲，
    /// 取消请求超时与发送任务，用指定错误结束尚在等待的请求。此方法不等待任务退出，显式 disconnect 另行排空。
    private func closeTransport(error: Error, expectedGeneration: UUID? = nil) {
        if let expectedGeneration, connectionID != expectedGeneration { return }
        // Fence callbacks before cancelling their socket/tasks. Old work may
        // finish later, but cannot observe or clear a replacement generation.
        connectionID = nil
        readerTask?.cancel()
        readerTask = nil
        connection?.cancel()
        connection = nil
        authenticatedVersion = nil
        coverageStates.removeAll(); coverageRevisions.removeAll(); coverageScopeGenerations.removeAll(); coverageEndedGenerations.removeAll(); coverageContinuation?.finish(); coverageContinuation = nil
        messageSendReadiness = nil
        negotiatedFrameCompression = nil
        inboundState = nil
        let waiters = responseWaiters.values
        responseWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.deadline.cancel()
            waiter.sendTask.cancel()
            waiter.continuation?.resume(throwing: error)
        }
        availabilityWaiter?.resume(throwing: error)
        availabilityWaiter = nil
        pendingAvailabilityHint = nil
        groupEventAvailabilityWaiter?.resume(throwing: error)
        groupEventAvailabilityWaiter = nil
        roomEventInbox = .init()
        accountRoomWaiter?.resume(throwing: error)
        accountRoomWaiter = nil
        accountRoomInbox = .init()
        liveActivityWaiter?.resume(throwing: error)
        liveActivityWaiter = nil
        pendingLiveActivityEvents.removeAll(keepingCapacity: false)
        authorPresentationWaiter?.resume(throwing: error)
        authorPresentationWaiter = nil
        authorPresentationInbox = nil
    }

    /// 从指定代际独占的接收缓冲读取下一帧，并规范化压缩表示。
    ///
    /// 优先返回已拆出的帧；解码器还有缓存时先用空追加提取完整帧，再决定是否读取新字节。
    /// 网络等待返回后先核对代际，才把字节追加到捕获的旧缓冲，避免旧回调写入替换连接。
    /// 同批多余帧暂存在该代际对象内；帧格式、预算、取消或连接错误向上传播。
    private func nextFrame(connection: any TLSByteConnection, generation: UUID) async throws -> Frame {
        try requireGeneration(generation)
        guard let state = inboundState, state.generation == generation else {
            throw TLSFrameConnectionError.connectionClosed
        }
        if !state.frames.isEmpty { return try normalizeInboundFrame(state.frames.removeFirst()) }
        while true {
            let frames: [Frame]
            if state.decoder.hasBufferedBytes {
                let bufferedFrames = try state.decoder.append(Data())
                if bufferedFrames.isEmpty {
                    let chunk = try await receiveChunk(connection: connection)
                    try requireGeneration(generation)
                    frames = try state.decoder.append(chunk)
                } else {
                    frames = bufferedFrames
                }
            } else {
                let chunk = try await receiveChunk(connection: connection)
                try requireGeneration(generation)
                frames = try state.decoder.append(chunk)
            }
            if let first = frames.first {
                state.frames.append(contentsOf: frames.dropFirst())
                return try normalizeInboundFrame(first)
            }
        }
    }

    /// 按当前协商解压一次入站载荷，并移除 compressed 标志。
    ///
    /// 未知标志被拒绝；压缩帧要求已协商 zlib，使用连接载荷预算和默认扩展比上限。
    /// 解压失败统一映射为 unsupportedCompression。headerBoundRequestID 保留给上层验证与恢复请求号。
    /// 无标志帧直接返回，此方法不解析 protobuf 或检查业务授权。
    private func normalizeInboundFrame(_ frame: Frame) throws -> Frame {
        guard !frame.flags.isEmpty else { return frame }
        let knownFlags: FrameFlags = [.compressed, .headerBoundRequestID]
        guard frame.flags.subtracting(knownFlags).isEmpty else {
            throw TLSFrameConnectionError.unsupportedFrameFlags
        }
        guard frame.flags.contains(.compressed) else { return frame }
        guard negotiatedFrameCompression == .zlib else {
            if frame.flags.contains(.compressed) {
                throw TLSFrameConnectionError.unsupportedCompression
            }
            throw TLSFrameConnectionError.unsupportedFrameFlags
        }
        let payload: Data
        do {
            payload = try ZlibFrameCompression.decompress(
                frame.payload,
                maximumOutputBytes: limits.maximumPayloadBytes,
                maximumExpansionRatio: ZlibFrameCompression.defaultMaximumExpansionRatio
            )
        } catch {
            throw TLSFrameConnectionError.unsupportedCompression
        }
        return .init(
            version: frame.version,
            flags: frame.flags.subtracting(.compressed),
            command: frame.command,
            requestID: frame.requestID,
            payload: payload
        )
    }

    /// 读取最多一个最大载荷加帧头大小的字节片段；调用取消时取消底层连接，完成后由 nextFrame 核对代际。
    private func receiveChunk(connection: any TLSByteConnection) async throws -> Data {
        try await withTaskCancellationHandler(operation: {
            try await connection.receive(maximumLength: limits.maximumPayloadBytes + Frame.headerLength)
        }, onCancel: { connection.cancel() })
    }

}
