import AVFoundation
import Foundation
import ImageIO
import IMClientKit
import IMCore
import UniformTypeIdentifiers

/// Presentation metadata for a durable, account-local selection. Paths are not
/// part of a draft or upload identity, and preview consumers borrow separately.
struct StagedConversationAttachment: Hashable, Identifiable, Sendable {
    let id: UUID
    let localAssetID: LocalResourceAssetID
    let displayName: String
    let contentType: String
    let byteCount: Int64
    let availability: LocalResourceAsset.Availability
    let imageDimensions: LocalResourceImageDimensions?
    let durationMilliseconds: Int64?
    init(asset: LocalResourceAsset) {
        id = asset.id.value; localAssetID = asset.id; displayName = asset.displayName.value
        contentType = asset.contentType.value; byteCount = asset.byteCount; availability = asset.availability
        imageDimensions = asset.imageDimensions
        durationMilliseconds = asset.durationMilliseconds
    }
    init(id: UUID, localAssetID: LocalResourceAssetID, displayName: String, contentType: String, byteCount: Int64,
         availability: LocalResourceAsset.Availability = .local, imageDimensions: LocalResourceImageDimensions? = nil,
         durationMilliseconds: Int64? = nil) {
        self.id = id; self.localAssetID = localAssetID; self.displayName = displayName
        self.contentType = contentType; self.byteCount = byteCount; self.availability = availability
        self.imageDimensions = imageDimensions
        self.durationMilliseconds = durationMilliseconds
    }
    init(id: UUID, displayName: String, contentType: String, byteCount: Int64) {
        self.init(id: id, localAssetID: .init(id), displayName: displayName, contentType: contentType, byteCount: byteCount)
    }
}

nonisolated struct NormalizedPhoto: Sendable {
    enum Format: Sendable { case jpeg, png }
    let data: Data
    let format: Format
    var imageDimensions: LocalResourceImageDimensions? = nil
    var displayName: String { format == .png ? "照片.png" : "照片.jpg" }
    var contentType: String { format == .png ? "image/png" : "image/jpeg" }
}

protocol ConversationAttachmentStaging: Sendable {
    func stageImportedFile(at sourceURL: URL, purpose: LocalResourceAssetPurpose) async throws -> StagedConversationAttachment
    func stageNormalizedPhoto(_ photo: NormalizedPhoto, purpose: LocalResourceAssetPurpose) async throws -> StagedConversationAttachment
    func selectedAttachments(purpose: LocalResourceAssetPurpose) async throws -> [StagedConversationAttachment]
    func borrow(_ context: LocalResourceReadContext) async throws -> ResourceFileLease
    func discard(_ attachment: StagedConversationAttachment) async
}

protocol ConversationAttachmentUploading: Sendable {
    /// 仅在边缘报告扫描器已批准可用之后才返回。
    ///
    /// - Parameter attachment: 已暂存、待上传的会话附件。
    /// - Returns: 扫描器批准后可写入消息的安全媒体引用。
    /// - Throws: 上传失败或扫描器拒绝时抛出。
    func upload(_ attachment: StagedConversationAttachment) async throws -> MediaReference
}

enum ConversationAttachmentStagingError: Error, Equatable, Sendable {
    case notRegularFile
    case invalidByteCount
    case fileTooLarge
    case stagingQuotaExceeded
    case fileSystemFailure
}

struct ConversationAttachmentStagingPolicy: Equatable, Sendable {
    let maximumFileBytes: Int64
    let maximumFileCount: Int
    init(maximumFileBytes: Int64, maximumFileCount: Int) {
        precondition(maximumFileBytes > 0 && (1...256).contains(maximumFileCount))
        self.maximumFileBytes = maximumFileBytes; self.maximumFileCount = maximumFileCount
    }
    static let standard = Self(maximumFileBytes: 50 * 1_024 * 1_024, maximumFileCount: 64)
}

/// iOS selection boundary. ResourceCenter is the sole byte owner; this adapter
/// owns the security-scoped input access and drains it before account teardown.
actor FileConversationAttachmentStager: ConversationAttachmentStaging {
    private let resources: ResourceCenter
    private let policy: ConversationAttachmentStagingPolicy
    private let operations = ResourceOperationScope(limit: 4)
    private var closed = false
    init(resources: ResourceCenter, policy: ConversationAttachmentStagingPolicy = .standard) {
        self.resources = resources; self.policy = policy
    }

    func stageImportedFile(at sourceURL: URL, purpose: LocalResourceAssetPurpose) async throws -> StagedConversationAttachment {
        try requireOpen()
        return try await operations.run(onCancelledValue: { asset in
            try? await self.resources.discardLocalSelection(asset.localAssetID)
        }) { try await self.importFile(sourceURL, purpose: purpose) }
    }
    func stageNormalizedPhoto(_ photo: NormalizedPhoto, purpose: LocalResourceAssetPurpose) async throws -> StagedConversationAttachment {
        try requireOpen()
        return try await operations.run(onCancelledValue: { asset in
            try? await self.resources.discardLocalSelection(asset.localAssetID)
        }) {
            guard !photo.data.isEmpty else { throw ConversationAttachmentStagingError.invalidByteCount }
            guard photo.data.count <= self.policy.maximumFileBytes else { throw ConversationAttachmentStagingError.fileTooLarge }
            let isMessageDraft: Bool
            if case .messageDraft = purpose { isMessageDraft = true } else { isMessageDraft = false }
            let source = CGImageSourceCreateWithData(photo.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            let dimensions = photo.imageDimensions ?? source.flatMap(Self.extractImageDimensions(from:))
            let posterJPEG = isMessageDraft ? source.flatMap(Self.makeImagePreviewJPEG(from:)) : nil
            let asset: LocalResourceAsset
            do {
                asset = try await self.resources.importLocal(data: photo.data, displayName: .init(photo.displayName),
                    contentType: .init(photo.contentType), purpose: purpose, imageDimensions: dimensions,
                    posterJPEG: posterJPEG, maximumBytes: self.policy.maximumFileBytes,
                    maximumSelections: self.policy.maximumFileCount)
            } catch ResourceStorageError.capacityExceeded { throw ConversationAttachmentStagingError.stagingQuotaExceeded }
            do { try await self.requireOpen() }
            catch { try? await self.resources.discardLocalSelection(asset.id); throw error }
            return .init(asset: asset)
        }
    }
    private func importFile(_ source: URL, purpose: LocalResourceAssetPurpose) async throws -> StagedConversationAttachment {
        try requireOpen()
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.nameKey,.contentTypeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw ConversationAttachmentStagingError.notRegularFile }
        guard let size = values.fileSize, size > 0 else { throw ConversationAttachmentStagingError.invalidByteCount }
        guard Int64(size) <= policy.maximumFileBytes else { throw ConversationAttachmentStagingError.fileTooLarge }
        let type = values.contentType ?? UTType(filenameExtension: source.pathExtension.lowercased()) ?? .data
        let resolvedMIME = type.preferredMIMEType ?? "application/octet-stream"
        let isMessageDraft: Bool
        if case .messageDraft = purpose { isMessageDraft = true } else { isMessageDraft = false }
        var dimensions: LocalResourceImageDimensions? = nil
        var durationMilliseconds: Int64? = nil
        var posterJPEG: Data? = nil
        if resolvedMIME.hasPrefix("image/"), type.conforms(to: .image),
           let imageSource = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) {
            dimensions = Self.extractImageDimensions(from: imageSource)
            if isMessageDraft {
                posterJPEG = Self.makeImagePreviewJPEG(from: imageSource)
            }
        } else if resolvedMIME.hasPrefix("video/") || type.conforms(to: .movie) || type.conforms(to: .video) {
            let extracted = await Self.extractVideoMetadata(at: source)
            if resolvedMIME.hasPrefix("video/") {
                dimensions = extracted.dimensions
                durationMilliseconds = extracted.durationMilliseconds
                posterJPEG = isMessageDraft ? extracted.posterJPEG : nil
            }
        } else if resolvedMIME.hasPrefix("audio/") || type.conforms(to: .audio) {
            if resolvedMIME.hasPrefix("audio/") {
                durationMilliseconds = await Self.extractMediaDurationMilliseconds(at: source)
            }
        }
        let asset: LocalResourceAsset
        do {
            asset = try await resources.importLocal(at: source, displayName: .init(values.name ?? source.lastPathComponent),
                contentType: .init(resolvedMIME), purpose: purpose, imageDimensions: dimensions,
                durationMilliseconds: durationMilliseconds, posterJPEG: posterJPEG,
                maximumBytes: policy.maximumFileBytes, maximumSelections: policy.maximumFileCount)
        } catch ResourceStorageError.capacityExceeded { throw ConversationAttachmentStagingError.stagingQuotaExceeded }
        do { try requireOpen() }
        catch { try? await resources.discardLocalSelection(asset.id); throw error }
        return .init(asset: asset)
    }

    private struct ExtractedVideoMetadata: Sendable {
        let dimensions: LocalResourceImageDimensions?
        let durationMilliseconds: Int64?
        let posterJPEG: Data?
    }

    private static func extractMediaDurationMilliseconds(at url: URL) async -> Int64? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return nil }
        let millis = Int64((seconds * 1000.0).rounded())
        guard millis >= 1 else { return nil }
        return min(millis, ResourceUploadRequest.maximumClientDurationMilliseconds)
    }

    private static func extractVideoMetadata(at url: URL) async -> ExtractedVideoMetadata {
        let asset = AVURLAsset(url: url)
        let durationMilliseconds = await extractMediaDurationMilliseconds(at: url)
        var dimensions: LocalResourceImageDimensions? = nil
        if let tracks = try? await asset.loadTracks(withMediaType: .video),
           let track = tracks.first,
           let (naturalSize, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let displaySize = naturalSize.applying(transform)
            let width = Int(abs(displaySize.width).rounded())
            let height = Int(abs(displaySize.height).rounded())
            dimensions = try? LocalResourceImageDimensions(width: width, height: height)
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        var cgImage: CGImage?
        if let frame = try? await generator.image(at: .zero) {
            cgImage = frame.image
        } else if let frame = try? await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)) {
            cgImage = frame.image
        }
        if dimensions == nil, let cgImage {
            dimensions = try? LocalResourceImageDimensions(width: cgImage.width, height: cgImage.height)
        }
        let posterJPEG = cgImage.flatMap { encodePosterJPEG($0) }
        return ExtractedVideoMetadata(
            dimensions: dimensions,
            durationMilliseconds: durationMilliseconds,
            posterJPEG: posterJPEG
        )
    }

    private static func extractImageDimensions(from source: CGImageSource) -> LocalResourceImageDimensions? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return try? LocalResourceImageDimensions(
            width: (5...8).contains(orientation) ? height : width,
            height: (5...8).contains(orientation) ? width : height
        )
    }

    /// 为图片消息附件在本机生成有界 JPEG 预览图（≤ 200 KiB），避免服务端重复解码与 PNG 转码。
    private static func makeImagePreviewJPEG(from source: CGImageSource) -> Data? {
        let preferredLimit = 200 * 1_024
        let attempts: [(maxPixelSize: Int, qualities: [Double])] = [
            (1280, [0.78, 0.62, 0.45]),
            (960, [0.62, 0.45]),
        ]
        var fallback: Data?
        for attempt in attempts {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: attempt.maxPixelSize,
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                continue
            }
            for quality in attempt.qualities {
                guard let encoded = encodeJPEG(thumbnail, quality: quality) else { continue }
                if encoded.count <= preferredLimit {
                    return encoded
                }
                if encoded.count <= ResourceUploadRequest.maximumClientPosterBytes,
                   fallback == nil || encoded.count < (fallback?.count ?? Int.max) {
                    fallback = encoded
                }
            }
        }
        return fallback
    }

    private static func encodePosterJPEG(_ image: CGImage) -> Data? {
        let preferredLimit = 200 * 1_024
        for quality in [0.72, 0.50, 0.35] {
            guard let data = encodeJPEG(image, quality: quality) else { continue }
            if data.count <= preferredLimit || quality == 0.35 {
                return data.count <= ResourceUploadRequest.maximumClientPosterBytes ? data : nil
            }
        }
        return nil
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let data = buffer as Data
        guard data.count >= 4, data[data.startIndex] == 0xFF, data[data.index(after: data.startIndex)] == 0xD8 else {
            return nil
        }
        return data
    }
    func selectedAttachments(purpose: LocalResourceAssetPurpose) async throws -> [StagedConversationAttachment] {
        try requireOpen()
        return try await resources.selectedLocalAssets(purpose: purpose).map(StagedConversationAttachment.init(asset:))
    }
    func borrow(_ context: LocalResourceReadContext) async throws -> ResourceFileLease {
        try requireOpen()
        return try await resources.borrowLocalOriginal(for: context)
    }
    func discard(_ attachment: StagedConversationAttachment) async {
        guard !closed else { return }
        try? await resources.discardLocalSelection(attachment.localAssetID)
    }
    func close() async {
        closed = true
        await operations.close()
    }
    private func requireOpen() throws {
        try Task.checkCancellation(); guard !closed else { throw CancellationError() }
    }
}

/// 账号范围的前台上传任务所有者。
///
/// 上传意图先持久化；调用者取消只结束观察，账号活动继续执行。
/// 关闭时停止新上传，取消并等待已接收任务，随后 App 才能清理暂存。
actor ForegroundConversationAttachmentUploader: ConversationAttachmentUploading {
    private var isClosed = false
    private var transfers: [UUID: Task<MediaReference, Error>] = [:]
    let durable: any DurableConversationSending

    init(durable: any DurableConversationSending) {
        self.durable = durable
    }

    /// 上传暂存附件并等待媒体达到可用状态。
    ///
    /// - Parameter attachment: 当前账号拥有、在上传期间保持可读的暂存附件。
    /// - Returns: 可提交到消息命令的媒体引用，不包含 provider URL。
    /// - Throws: 取消、上传器已关闭或 ClientKit 的传输／扫描错误。
    ///   返回引用不表示消息本身已被服务端接受。
    func upload(_ attachment: StagedConversationAttachment) async throws -> MediaReference {
        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }
        let id = UUID()
        // Cancelling the task ends its database observation. Durable transfer
        // work is independently owned and drained by the account runtime.
        let task = Task { try await self.performUpload(attachment) }
        transfers[id] = task
        defer { transfers.removeValue(forKey: id) }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            guard !isClosed else { throw CancellationError() }
            return result
        } onCancel: { task.cancel() }
    }

    /// 终止上传器，取消并等待全部已接收上传。
    ///
    /// 底层任务忽略取消时仍等待其返回，避免先删除它正在读取的暂存文件。
    func close() async {
        isClosed = true
        await durable.close()
        let pending = Array(transfers.values)
        for task in pending { task.cancel() }
        for task in pending { _ = await task.result }
    }

    private func performUpload(_ attachment: StagedConversationAttachment) async throws -> MediaReference {
        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }
        return try await durable.upload(attachment, usage: .userAvatar)
    }
}


/// Bridges the account-owned durable uploader to profile intent preparation.
/// The staged UUID is also the upload/job/media identity across restarts.
struct ProfileAvatarUploadAdapter: ProfileAvatarPreparing {
    let uploader: any ConversationAttachmentUploading
    func ensureReady(_ source: ProfileAvatarUpload) async throws -> AvatarReference {
        let media = try await uploader.upload(.init(id: source.id, localAssetID: source.localAssetID,
            displayName: source.displayName, contentType: source.contentType, byteCount: source.byteCount))
        return .init(mediaID: media.mediaID)
    }
}
