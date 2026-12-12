import Foundation

public enum ResourceCapabilityUsage: String, Codable, Sendable {
    case messageAttachment, userAvatar, groupAvatar

    public init(_ usage: ResourceUsage) {
        switch usage {
        case .messageAttachment: self = .messageAttachment
        case .userAvatar: self = .userAvatar
        case .groupAvatar: self = .groupAvatar
        }
    }
}

/// Ordered MIME rules. A more specific match always wins over the file fallback.
public struct ResourceContentLimit: Codable, Equatable, Sendable {
    public let contentType: String
    public let maximumBytes: Int64

    fileprivate func accepts(_ type: String) -> Bool {
        contentType == "*/*" || type == contentType ||
            (contentType.hasSuffix("/*") && type.hasPrefix(contentType.dropLast()))
    }
}

/// Capabilities describe new uploads to the current binding. An individual
/// download plan remains authoritative for its object's range support.
public struct ResourceCapabilities: Codable, Equatable, Sendable {
    public let version: Int
    public let uploadModes: [ResourceTransferMode]
    public let maximumBytes: Int64
    public let maximumImageBytes: Int64?
    public let allowedUsages: [ResourceCapabilityUsage]
    public let maximumParts: Int
    public let backgroundTransfer: Bool
    public let uploadPartBytes: Int64?
    public let maximumTargetBatch: Int
    public let maximumAvatarBytes: Int64?
    public let maximumPreviewBytes: Int64
    public let maximumThumbnailBytes: Int64
    public let maximumAttachments: Int
    public let attachmentLimits: [ResourceContentLimit]
    public let avatarLimits: [ResourceContentLimit]
    /// Present when the adapter can authorize both foreground single-range
    /// reads and exact, individually delegated background intervals.
    public let rangeBlockBytes: Int64?

    public init(version: Int = 3, uploadModes: [ResourceTransferMode], maximumBytes: Int64,
                allowedUsages: [ResourceCapabilityUsage], maximumParts: Int, backgroundTransfer: Bool,
                maximumImageBytes: Int64? = nil, supportsRange: Bool = false) throws {
        guard version == 3, !uploadModes.isEmpty, uploadModes.allSatisfy(\.isUpload),
              Set(uploadModes).count == uploadModes.count,
              maximumBytes > 0, maximumImageBytes.map({ $0 > 0 && $0 <= maximumBytes }) ?? true,
              !allowedUsages.isEmpty, Set(allowedUsages).count == allowedUsages.count,
              (0...10_000).contains(maximumParts), maximumParts == 0 || uploadModes.contains(.httpPartPut)
        else { throw ResourceValidationError.invalidUploadRequest }
        self.version = version
        self.uploadModes = uploadModes
        self.maximumBytes = maximumBytes
        self.maximumImageBytes = maximumImageBytes
        self.uploadPartBytes = maximumParts > 0 ? 8 * 1_024 * 1_024 : nil
        self.maximumTargetBatch = ResourceUploadTargetsRequest.maximumTargetBatch
        self.maximumAvatarBytes = allowedUsages.contains(where: { $0 != .messageAttachment })
            ? min(maximumBytes, Int64(ResourceClientPreviews.maximumPosterBytes)) : nil
        self.maximumPreviewBytes = Int64(ResourceClientPreviews.maximumPosterBytes)
        self.maximumThumbnailBytes = Int64(ResourceClientPreviews.maximumThumbnailBytes)
        self.maximumAttachments = MessageCommandLimits.maxMediaAttachments
        self.attachmentLimits = allowedUsages.contains(.messageAttachment) ? [
            .init(contentType: "image/*", maximumBytes: maximumImageBytes ?? maximumBytes),
            .init(contentType: "video/*", maximumBytes: maximumBytes),
            .init(contentType: "audio/*", maximumBytes: maximumBytes),
            .init(contentType: "*/*", maximumBytes: maximumBytes)
        ] : []
        self.avatarLimits = maximumAvatarBytes.map { [.init(contentType: "image/jpeg", maximumBytes: $0)] } ?? []
        self.rangeBlockBytes = supportsRange ? ResourceBlockManifest.blockByteCount : nil
        self.allowedUsages = allowedUsages
        self.maximumParts = maximumParts
        self.backgroundTransfer = backgroundTransfer
    }

    public func maximumUploadBytes(for usage: ResourceCapabilityUsage, contentType: String) -> Int64? {
        guard allowedUsages.contains(usage), ResourceMetadataValidation.contentType(contentType) else { return nil }
        let rules = usage == .messageAttachment ? attachmentLimits : avatarLimits
        return rules.first { $0.accepts(contentType) }?.maximumBytes
    }

    private enum CodingKeys: String, CodingKey {
        case version, uploadModes, maximumBytes, maximumImageBytes, allowedUsages, maximumParts, backgroundTransfer
        case uploadPartBytes, maximumTargetBatch, maximumAvatarBytes, maximumPreviewBytes, maximumThumbnailBytes
        case maximumAttachments, attachmentLimits, avatarLimits, rangeBlockBytes
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let blockSize = try values.decodeIfPresent(Int64.self, forKey: .rangeBlockBytes)
        try self.init(version: values.decode(Int.self, forKey: .version),
            uploadModes: values.decode([ResourceTransferMode].self, forKey: .uploadModes),
            maximumBytes: values.decode(Int64.self, forKey: .maximumBytes),
            allowedUsages: values.decode([ResourceCapabilityUsage].self, forKey: .allowedUsages),
            maximumParts: values.decode(Int.self, forKey: .maximumParts),
            backgroundTransfer: values.decode(Bool.self, forKey: .backgroundTransfer),
            maximumImageBytes: values.decodeIfPresent(Int64.self, forKey: .maximumImageBytes),
            supportsRange: blockSize != nil)
        guard blockSize == rangeBlockBytes,
              try values.decodeIfPresent(Int64.self, forKey: .uploadPartBytes) == uploadPartBytes,
              try values.decode(Int.self, forKey: .maximumTargetBatch) == maximumTargetBatch,
              try values.decodeIfPresent(Int64.self, forKey: .maximumAvatarBytes) == maximumAvatarBytes,
              try values.decode(Int64.self, forKey: .maximumPreviewBytes) == maximumPreviewBytes,
              try values.decode(Int64.self, forKey: .maximumThumbnailBytes) == maximumThumbnailBytes,
              try values.decode(Int.self, forKey: .maximumAttachments) == maximumAttachments,
              try values.decode([ResourceContentLimit].self, forKey: .attachmentLimits) == attachmentLimits,
              try values.decode([ResourceContentLimit].self, forKey: .avatarLimits) == avatarLimits
        else { throw ResourceValidationError.invalidUploadRequest }
    }
}
