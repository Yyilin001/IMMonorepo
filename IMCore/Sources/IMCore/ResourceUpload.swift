import Foundation

/// Dimensions of the oriented upload bytes. Client declarations are layout
/// hints until the server decoder verifies them; this value grants no access.
public struct ResourcePixelDimensions: Equatable, Hashable, Codable, Sendable {
    public let width: Int
    public let height: Int
    public init(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
              width <= 40_000_000 / height else { throw ResourceValidationError.invalidUploadRequest }
        self.width = width; self.height = height
    }
    private enum CodingKeys: CodingKey { case width, height }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(width: values.decode(Int.self, forKey: .width), height: values.decode(Int.self, forKey: .height))
    }
}

public enum ResourceUploadSessionState: String, Codable, Sendable {
    case created, uploading, finalizing, completed, cancelled, expired, failed
}

public enum ResourceState: String, Codable, Sendable {
    case pending, verifying, scanning, processing, ready, rejected
    case deletionPending = "deletion_pending"
    case deleted
}

/// 上传准入请求；当前 actor/device 从认证会话取得，供应商信息不进入请求。
public struct ResourceUploadRequest: Equatable, Codable, Sendable {
    public static let maximumClientDurationMilliseconds: Int64 = 2_678_400_000

    public let operationID: MediaUploadOperationID
    public let mediaID: MediaID
    public let usage: ResourceUsage
    public let contentType: String
    public let byteCount: Int64
    public let checksum: ResourceChecksum
    public let clientModes: [ResourceTransferMode]
    public let displayName: ResourceDisplayName
    /// Persisted declaration, never a verified catalog descriptor.
    public let clientImageDimensions: ResourcePixelDimensions?
    /// Client-measured timed-media duration in milliseconds for video/audio uploads.
    public let clientDurationMilliseconds: Int64?
    public let previewManifest: ResourcePreviewManifest?
    /// Only the sender's local journal may retain bytes with an upload request.
    public let clientPreviews: ResourceClientPreviews?

    public init(operationID: MediaUploadOperationID, mediaID: MediaID, usage: ResourceUsage,
                contentType: String, byteCount: Int64, checksum: ResourceChecksum,
                clientModes: [ResourceTransferMode] = [.httpPut], displayName: ResourceDisplayName = .attachment,
                clientImageDimensions: ResourcePixelDimensions? = nil,
                clientDurationMilliseconds: Int64? = nil,
                clientPreviews: ResourceClientPreviews? = nil,
                previewManifest: ResourcePreviewManifest? = nil) throws {
        let isImage = contentType.hasPrefix("image/")
        let isVideo = contentType.hasPrefix("video/")
        let isAudio = contentType.hasPrefix("audio/")
        let isMessageAttachment: Bool = if case .messageAttachment = usage { true } else { false }
        let validDuration = clientDurationMilliseconds.map {
            (isVideo || isAudio) && (1...Self.maximumClientDurationMilliseconds).contains($0)
        } ?? true
        let computed = try clientPreviews.map(ResourcePreviewManifest.init)
        let validPreviews = clientPreviews.map { previews in
            if !isMessageAttachment { return previews.isAvatar }
            return (isImage || isVideo) && clientImageDimensions.map(previews.matches) == true
        } ?? true
        let declaration = computed ?? previewManifest
        if !isMessageAttachment, let declaration {
            guard contentType == "image/jpeg", clientImageDimensions?.width == 256, clientImageDimensions?.height == 256,
                  declaration.poster.byteCount == byteCount, declaration.poster.checksum == checksum
            else { throw ResourceValidationError.invalidUploadRequest }
        }
        guard ResourceMetadataValidation.contentType(contentType), byteCount > 0,
              !clientModes.isEmpty, clientModes.count <= ResourceTransferMode.allCases.count,
              Set(clientModes).count == clientModes.count, clientModes.allSatisfy(\.isUpload),
              clientImageDimensions == nil || isImage || isVideo,
              validDuration,
              previewManifest == nil || ((isImage || (isMessageAttachment && isVideo)) && clientImageDimensions != nil),
              computed == nil || previewManifest == nil || computed == previewManifest,
              validPreviews
        else { throw ResourceValidationError.invalidUploadRequest }
        self.operationID = operationID
        self.mediaID = mediaID
        self.usage = usage
        self.contentType = contentType
        self.byteCount = byteCount
        self.checksum = checksum
        self.clientModes = clientModes.sorted { $0.rawValue < $1.rawValue }
        self.displayName = displayName
        self.clientImageDimensions = clientImageDimensions
        self.clientDurationMilliseconds = clientDurationMilliseconds
        self.clientPreviews = clientPreviews
        self.previewManifest = computed ?? previewManifest
    }

    public func uploadDeclaration() throws -> Self {
        try Self(operationID: operationID, mediaID: mediaID, usage: usage, contentType: contentType,
                 byteCount: byteCount, checksum: checksum, clientModes: clientModes, displayName: displayName,
                 clientImageDimensions: clientImageDimensions, clientDurationMilliseconds: clientDurationMilliseconds,
                 previewManifest: previewManifest)
    }

    private enum CodingKeys: String, CodingKey {
        case operationID, mediaID, usage, contentType, byteCount, checksum, clientModes, displayName
        case clientImageDimensions, clientDurationMilliseconds, clientPreviews, previewManifest
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(operationID: values.decode(MediaUploadOperationID.self, forKey: .operationID),
                      mediaID: values.decode(MediaID.self, forKey: .mediaID), usage: values.decode(ResourceUsage.self, forKey: .usage),
                      contentType: values.decode(String.self, forKey: .contentType), byteCount: values.decode(Int64.self, forKey: .byteCount),
                      checksum: values.decode(ResourceChecksum.self, forKey: .checksum), clientModes: values.decode([ResourceTransferMode].self, forKey: .clientModes),
                      displayName: values.decode(ResourceDisplayName.self, forKey: .displayName),
                      clientImageDimensions: values.decodeIfPresent(ResourcePixelDimensions.self, forKey: .clientImageDimensions),
                      clientDurationMilliseconds: values.decodeIfPresent(Int64.self, forKey: .clientDurationMilliseconds),
                      clientPreviews: values.decodeIfPresent(ResourceClientPreviews.self, forKey: .clientPreviews),
                      previewManifest: values.decodeIfPresent(ResourcePreviewManifest.self, forKey: .previewManifest))
    }
}

/// 分片进度的有界回执。receipt 只标识确认结果，不得包含上传目标或管理凭据。
public struct ResourceUploadPart: Equatable, Codable, Sendable {
    public let number: Int
    public let byteCount: Int64
    public let checksum: ResourceChecksum?
    public let receipt: String?

    public init(number: Int, byteCount: Int64, checksum: ResourceChecksum? = nil, receipt: String? = nil) throws {
        guard (1...10_000).contains(number), byteCount > 0,
              receipt.map({ !$0.isEmpty && $0.utf8.count <= 4_096 && $0.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f } }) ?? true
        else { throw ResourceValidationError.invalidPart }
        self.number = number
        self.byteCount = byteCount
        self.checksum = checksum
        self.receipt = receipt
    }

    private enum CodingKeys: String, CodingKey { case number, byteCount, checksum, receipt }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(number: values.decode(Int.self, forKey: .number), byteCount: values.decode(Int64.self, forKey: .byteCount),
                      checksum: values.decodeIfPresent(ResourceChecksum.self, forKey: .checksum), receipt: values.decodeIfPresent(String.self, forKey: .receipt))
    }
}

/// 服务端确认的上传与处理状态；completed 只表示上传结束，交接消息还要求 resourceState 为 ready。
public struct ResourceUploadSession: Equatable, Codable, Sendable {
    public let locator: ResourceUploadLocator
    public let mediaID: MediaID
    public let generation: Int64
    public let state: ResourceUploadSessionState
    public let resourceState: ResourceState
    public let expiresAtUnixMilliseconds: Int64
    public let bindableUntilUnixMilliseconds: Int64?
    public let confirmedParts: [ResourceUploadPart]
    public let retryNotBeforeUnixMilliseconds: Int64?

    public var expiresAt: Date { ResourceTime.date(expiresAtUnixMilliseconds) }
    public var bindableUntil: Date? { bindableUntilUnixMilliseconds.map(ResourceTime.date) }
    public var retryNotBefore: Date? { retryNotBeforeUnixMilliseconds.map(ResourceTime.date) }

    public init(locator: ResourceUploadLocator, mediaID: MediaID, generation: Int64,
                state: ResourceUploadSessionState, resourceState: ResourceState,
                expiresAt: Date, bindableUntil: Date? = nil,
                confirmedParts: [ResourceUploadPart] = [], retryNotBefore: Date? = nil) throws {
        try self.init(locator: locator, mediaID: mediaID, generation: generation, state: state, resourceState: resourceState,
                      expiresAtUnixMilliseconds: ResourceTime.milliseconds(expiresAt),
                      bindableUntilUnixMilliseconds: bindableUntil.map(ResourceTime.milliseconds), confirmedParts: confirmedParts,
                      retryNotBeforeUnixMilliseconds: retryNotBefore.map(ResourceTime.milliseconds))
    }

    private init(locator: ResourceUploadLocator, mediaID: MediaID, generation: Int64,
                 state: ResourceUploadSessionState, resourceState: ResourceState,
                 expiresAtUnixMilliseconds: Int64, bindableUntilUnixMilliseconds: Int64?,
                 confirmedParts: [ResourceUploadPart], retryNotBeforeUnixMilliseconds: Int64?) throws {
        guard generation > 0, confirmedParts.count <= 10_000,
              Set(confirmedParts.map(\.number)).count == confirmedParts.count,
              resourceState != .ready || (state == .completed && bindableUntilUnixMilliseconds != nil)
        else { throw ResourceValidationError.invalidUploadSession }
        if state == .cancelled || state == .expired || state == .failed {
            guard resourceState != .ready, bindableUntilUnixMilliseconds == nil
            else { throw ResourceValidationError.invalidUploadSession }
        }
        self.locator = locator
        self.mediaID = mediaID
        self.generation = generation
        self.state = state
        self.resourceState = resourceState
        self.expiresAtUnixMilliseconds = expiresAtUnixMilliseconds
        self.bindableUntilUnixMilliseconds = bindableUntilUnixMilliseconds
        self.confirmedParts = confirmedParts.sorted { $0.number < $1.number }
        self.retryNotBeforeUnixMilliseconds = retryNotBeforeUnixMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case locator, mediaID, generation, state, resourceState, expiresAtUnixMilliseconds
        case bindableUntilUnixMilliseconds, confirmedParts, retryNotBeforeUnixMilliseconds
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(locator: values.decode(ResourceUploadLocator.self, forKey: .locator), mediaID: values.decode(MediaID.self, forKey: .mediaID),
                      generation: values.decode(Int64.self, forKey: .generation), state: values.decode(ResourceUploadSessionState.self, forKey: .state),
                      resourceState: values.decode(ResourceState.self, forKey: .resourceState),
                      expiresAtUnixMilliseconds: values.decode(Int64.self, forKey: .expiresAtUnixMilliseconds),
                      bindableUntilUnixMilliseconds: values.decodeIfPresent(Int64.self, forKey: .bindableUntilUnixMilliseconds),
                      confirmedParts: values.decode([ResourceUploadPart].self, forKey: .confirmedParts),
                      retryNotBeforeUnixMilliseconds: values.decodeIfPresent(Int64.self, forKey: .retryNotBeforeUnixMilliseconds))
    }
}

/// 刷新同一会话的目标，generation 是条件，不是授权证明。
public struct ResourceUploadTargetsRequest: Equatable, Codable, Sendable {
    public static let maximumTargetBatch = 16
    public let locator: ResourceUploadLocator
    public let generation: Int64
    public let partNumbers: [Int]
    public let background: Bool

    public init(locator: ResourceUploadLocator, generation: Int64, partNumbers: [Int] = [], background: Bool = false) throws {
        guard generation > 0, partNumbers.count <= Self.maximumTargetBatch, Set(partNumbers).count == partNumbers.count,
              partNumbers.allSatisfy({ (1...10_000).contains($0) })
        else { throw ResourceValidationError.invalidPart }
        self.background = background
        self.locator = locator
        self.generation = generation
        self.partNumbers = partNumbers.sorted()
    }

    private enum CodingKeys: String, CodingKey { case locator, generation, partNumbers, background }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(locator: values.decode(ResourceUploadLocator.self, forKey: .locator), generation: values.decode(Int64.self, forKey: .generation),
                      partNumbers: values.decode([Int].self, forKey: .partNumbers), background: values.decode(Bool.self, forKey: .background))
    }
}

/// finalize 的稳定操作身份是 (locator, generation, finalize)，重试不能改变分片事实。
public struct ResourceUploadFinalizeRequest: Equatable, Codable, Sendable {
    public let locator: ResourceUploadLocator
    public let generation: Int64
    public let parts: [ResourceUploadPart]

    public init(locator: ResourceUploadLocator, generation: Int64, parts: [ResourceUploadPart] = []) throws {
        guard generation > 0, parts.count <= 10_000, Set(parts.map(\.number)).count == parts.count
        else { throw ResourceValidationError.invalidPart }
        self.locator = locator
        self.generation = generation
        self.parts = parts.sorted { $0.number < $1.number }
    }

    private enum CodingKeys: String, CodingKey { case locator, generation, parts }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(locator: values.decode(ResourceUploadLocator.self, forKey: .locator), generation: values.decode(Int64.self, forKey: .generation),
                      parts: values.decode([ResourceUploadPart].self, forKey: .parts))
    }
}

public struct ResourceUploadCancelRequest: Equatable, Codable, Sendable {
    public let locator: ResourceUploadLocator
    public let generation: Int64

    public init(locator: ResourceUploadLocator, generation: Int64) throws {
        guard generation > 0 else { throw ResourceValidationError.invalidUploadSession }
        self.locator = locator
        self.generation = generation
    }

    private enum CodingKeys: String, CodingKey { case locator, generation }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(locator: values.decode(ResourceUploadLocator.self, forKey: .locator), generation: values.decode(Int64.self, forKey: .generation))
    }
}
