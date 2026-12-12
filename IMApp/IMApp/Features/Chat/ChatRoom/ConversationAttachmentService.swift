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
    case previewGenerationFailed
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
            let source = CGImageSourceCreateWithData(photo.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            guard let source else { throw ConversationAttachmentStagingError.previewGenerationFailed }
            guard case .messageDraft = purpose else {
                let pair = try Self.makeAvatar(from: source)
                return try await self.importAvatar(pair, purpose: purpose)
            }
            guard let dimensions = Self.extractImageDimensions(from: source) else {
                throw ConversationAttachmentStagingError.previewGenerationFailed
            }
            let previews = Self.makeImagePreviews(from: source, dimensions: dimensions)
            try Task.checkCancellation()
            let asset: LocalResourceAsset
            do {
                asset = try await self.resources.importLocal(data: photo.data, displayName: .init(photo.displayName),
                    contentType: .init(photo.contentType), purpose: purpose, imageDimensions: dimensions,
                    previews: previews, maximumBytes: self.policy.maximumFileBytes,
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
        guard case .messageDraft = purpose else {
            guard let input = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { throw ConversationAttachmentStagingError.previewGenerationFailed }
            return try await importAvatar(Self.makeAvatar(from: input), purpose: purpose)
        }
        var resolvedMIME = type.preferredMIMEType ?? "application/octet-stream"
        var dimensions: LocalResourceImageDimensions? = nil
        var durationMilliseconds: Int64? = nil
        var previews: ResourceClientPreviews?
        if resolvedMIME.hasPrefix("image/"), type.conforms(to: .image),
           let imageSource = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) {
            dimensions = Self.extractImageDimensions(from: imageSource)
            if let dimensions {
                previews = Self.makeImagePreviews(from: imageSource, dimensions: dimensions)
            }
        } else if resolvedMIME.hasPrefix("video/") {
            let extracted = await Self.extractVideoMetadata(at: source, includePreviews: true)
            dimensions = extracted.dimensions
            durationMilliseconds = extracted.durationMilliseconds
            previews = extracted.previews
        } else if resolvedMIME.hasPrefix("audio/") {
            durationMilliseconds = await Self.extractMediaDurationMilliseconds(AVURLAsset(url: source))
        }
        try Task.checkCancellation()
        // 用户通过文件选择器提供的原件仍可作为文件发送。扩展名本身不能证明媒体可展示。
        if (resolvedMIME.hasPrefix("image/") && dimensions == nil)
            || (resolvedMIME.hasPrefix("video/") && (dimensions == nil || durationMilliseconds == nil))
            || (resolvedMIME.hasPrefix("audio/") && durationMilliseconds == nil) {
            resolvedMIME = "application/octet-stream"
            dimensions = nil
            durationMilliseconds = nil
            previews = nil
        }
        let asset: LocalResourceAsset
        do {
            asset = try await resources.importLocal(at: source, displayName: .init(values.name ?? source.lastPathComponent),
                contentType: .init(resolvedMIME), purpose: purpose, imageDimensions: dimensions,
                durationMilliseconds: durationMilliseconds, previews: previews,
                maximumBytes: policy.maximumFileBytes, maximumSelections: policy.maximumFileCount)
        } catch ResourceStorageError.capacityExceeded { throw ConversationAttachmentStagingError.stagingQuotaExceeded }
        do { try requireOpen() }
        catch { try? await resources.discardLocalSelection(asset.id); throw error }
        return .init(asset: asset)
    }

    // The only persisted avatar original is the 256px rendition. Neither source
    // metadata nor the uncropped photo is copied to the account or uploaded.
    private static func makeAvatar(from source: CGImageSource) throws -> ResourceClientPreviews {
        try Task.checkCancellation()
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 80_000_000 / height,
              let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw ConversationAttachmentStagingError.previewGenerationFailed }
        let edge = min(oriented.width, oriented.height)
        let square = CGRect(x: (oriented.width - edge) / 2, y: (oriented.height - edge) / 2,
                            width: edge, height: edge)
        let output = try LocalResourceImageDimensions(width: 256, height: 256)
        guard let crop = oriented.cropping(to: square),
              let full = previewJPEG(crop, dimensions: output, edges: [256], qualities: [0.92, 0.78, 0.6],
                                     maximumBytes: ResourceClientPreviews.maximumPosterBytes),
              let small = previewJPEG(crop, dimensions: output, edges: [128], qualities: [0.88, 0.72, 0.55],
                                      maximumBytes: ResourceClientPreviews.maximumThumbnailBytes) else {
            try Task.checkCancellation()
            throw ConversationAttachmentStagingError.previewGenerationFailed
        }
        return try .init(thumbnailJPEG: small, posterJPEG: full)
    }

    private func importAvatar(_ pair: ResourceClientPreviews, purpose: LocalResourceAssetPurpose) async throws -> StagedConversationAttachment {
        try requireOpen()
        guard pair.posterJPEG.count <= policy.maximumFileBytes else { throw ConversationAttachmentStagingError.fileTooLarge }
        do {
            let asset = try await resources.importLocal(data: pair.posterJPEG, displayName: .init("头像.jpg"),
                contentType: .init("image/jpeg"), purpose: purpose, imageDimensions: .init(width: 256, height: 256),
                previews: pair, maximumBytes: policy.maximumFileBytes, maximumSelections: policy.maximumFileCount)
            do { try requireOpen() }
            catch { try? await resources.discardLocalSelection(asset.id); throw error }
            return .init(asset: asset)
        } catch ResourceStorageError.capacityExceeded { throw ConversationAttachmentStagingError.stagingQuotaExceeded }
    }

    private struct ExtractedVideoMetadata: Sendable {
        let dimensions: LocalResourceImageDimensions?
        let durationMilliseconds: Int64?
        let previews: ResourceClientPreviews?
    }

    private static func extractMediaDurationMilliseconds(_ asset: AVURLAsset) async -> Int64? {
        guard let duration = try? await asset.load(.duration) else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return nil }
        guard let millis = Int64(exactly: (seconds * 1000.0).rounded()),
              (1...ResourceUploadRequest.maximumClientDurationMilliseconds).contains(millis) else { return nil }
        return millis
    }

    private static func extractVideoMetadata(at url: URL, includePreviews: Bool) async -> ExtractedVideoMetadata {
        let asset = AVURLAsset(url: url)
        let durationMilliseconds = await extractMediaDurationMilliseconds(asset)
        var dimensions: LocalResourceImageDimensions? = nil
        if !Task.isCancelled, let tracks = try? await asset.loadTracks(withMediaType: .video),
           let track = tracks.first,
           let (naturalSize, transform) = try? await track.load(.naturalSize, .preferredTransform),
           let width = Int(exactly: CGRect(origin: .zero, size: naturalSize).applying(transform).width.rounded()),
           let height = Int(exactly: CGRect(origin: .zero, size: naturalSize).applying(transform).height.rounded()) {
            dimensions = try? LocalResourceImageDimensions(width: width, height: height)
        }
        guard includePreviews, !Task.isCancelled, let dimensions, let durationMilliseconds else {
            return .init(dimensions: dimensions, durationMilliseconds: durationMilliseconds, previews: nil)
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        var cgImage: CGImage?
        if let frame = try? await generator.image(at: .zero) {
            cgImage = frame.image
        } else if !Task.isCancelled, let frame = try? await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)) {
            cgImage = frame.image
        }
        return ExtractedVideoMetadata(
            dimensions: dimensions,
            durationMilliseconds: durationMilliseconds,
            previews: cgImage.flatMap { makePreviews($0, dimensions: dimensions) }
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

    /// 原件按显示方向只解码一次。两档 JPEG 共用有界像素，编码超限时不重读原件。
    private static func makeImagePreviews(
        from source: CGImageSource, dimensions: LocalResourceImageDimensions
    ) -> ResourceClientPreviews? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 1280,
        ]
        guard !Task.isCancelled,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return makePreviews(image, dimensions: dimensions)
    }

    private static func makePreviews(
        _ image: CGImage, dimensions: LocalResourceImageDimensions
    ) -> ResourceClientPreviews? {
        guard let poster = previewJPEG(image, dimensions: dimensions, edges: [1280, 960, 640, 480],
                                       qualities: [0.90, 0.85, 0.80, 0.75, 0.68, 0.58, 0.48, 0.38], maximumBytes: ResourceClientPreviews.maximumPosterBytes),
              let thumbnail = previewJPEG(image, dimensions: dimensions, edges: [320, 240],
                                          qualities: [0.86, 0.80, 0.72, 0.62, 0.50], maximumBytes: ResourceClientPreviews.maximumThumbnailBytes)
        else { return nil }
        return try? ResourceClientPreviews(thumbnailJPEG: thumbnail, posterJPEG: poster)
    }

    private static func previewJPEG(
        _ image: CGImage, dimensions: LocalResourceImageDimensions,
        edges: [Int], qualities: [Double], maximumBytes: Int
    ) -> Data? {
        let originalEdge = max(dimensions.width, dimensions.height)
        var previousEdge = Int.max
        for limit in edges {
            guard !Task.isCancelled else { return nil }
            let edge = min(limit, originalEdge)
            guard edge < previousEdge else { continue }
            previousEdge = edge
            // 从原图尺寸独立取整，避免横竖屏转换和视频偶数像素取整的误差叠加。
            let width = max(1, (dimensions.width * edge + originalEdge / 2) / originalEdge)
            let height = max(1, (dimensions.height * edge + originalEdge / 2) / originalEdge)
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
            guard let scaled = context.makeImage() else { return nil }
            for quality in qualities {
                guard !Task.isCancelled else { return nil }
                guard let data = encodeJPEG(scaled, quality: quality), data.count <= maximumBytes,
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let decoded = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
                      decoded.width == width, decoded.height == height else { continue }
                return data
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
        return buffer as Data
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
