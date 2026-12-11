import AVKit
import Foundation
import ImageIO
import IMClientKit
import IMCore
import SwiftUI
import UniformTypeIdentifiers

struct SendableImage: @unchecked Sendable {
    let image: PlatformImage
}

private struct MediaThumbnailCacheKey: EnvironmentKey {
    static let defaultValue: LocalMediaThumbnailCache? = nil
}

extension EnvironmentValues {
    var mediaThumbnailCache: LocalMediaThumbnailCache? {
        get { self[MediaThumbnailCacheKey.self] }
        set { self[MediaThumbnailCacheKey.self] = newValue }
    }
}

/// 单次账号激活拥有的有界缩略图缓存。
///
/// 只接受当前账号持久/缓存根内的本地文件；同一类型、尺寸与路径共享解码，
/// 最多缓存256项和32MiB已解码像素，两个解码任务及16个有界等待者。
/// 解码不在 MainActor 执行。关闭等待任务并拒绝迟到结果，避免旧图片重新进入缓存。
actor LocalMediaThumbnailCache {
    enum Kind: Hashable, Sendable { case image, video }
    typealias Decoder = @Sendable (URL, Int) async -> SendableImage?
    private let directories: [URL]
    private let decode: Decoder
    private var isClosed = false

    init(directories: [URL], decode: @escaping Decoder = LocalMediaThumbnailCache.decodeImage) {
        self.directories = directories.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        self.decode = decode
    }

    /// 终止缓存，释放已存图片并取消、等待解码任务。
    ///
    /// ImageIO 同步解码未必立即响应取消；结束后的结果不会重新缓存或返回给旧调用者。
    func close() async {
        isClosed = true
        for waiter in decodeWaiters.values { waiter.finish() }
        decodeWaiters.removeAll()
        images.removeAll(); inputAliases.removeAll()
        costs.removeAll(); decodedBytes = 0
        recency.removeAll()
        let tasks = Array(inFlight.values)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
        inFlight.removeAll()
    }

    private struct Key: Hashable, Sendable {
        let path: String
        let maximumPixelSize: Int
        let kind: Kind
    }

    private let maximumEntryCount = 256
    private let maximumDecodedBytes = 32 * 1_024 * 1_024
    private var decodedBytes = 0
    private var reservedDecodeBytes = 0
    private var costs: [Key: Int] = [:]
    private var images: [Key: SendableImage] = [:]
    private var inputAliases: [Key: Key] = [:]
    private var recency: [Key] = []
    private var inFlight: [Key: Task<SendableImage?, Never>] = [:]
    private var decodeWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    var decodeCounts: (active: Int, waiting: Int) { (inFlight.count, decodeWaiters.count) }

    /// Looks up previously decoded pixels without touching the filesystem,
    /// joining a decoder, or starting work. Callers must first validate the
    /// account's current message-scoped preview authorization.
    func cachedThumbnail(fileURL: URL, maximumPixelSize: Int) -> SendableImage? {
        guard !isClosed, !Task.isCancelled else { return nil }
        let input = Key(path: fileURL.standardizedFileURL.path, maximumPixelSize: maximumPixelSize, kind: .image)
        let key = inputAliases[input] ?? input
        guard let image = images[key] else { return nil }
        touch(key)
        return image
    }

    /// 读取或生成本地文件的缩略图。
    ///
    /// - Parameters:
    ///   - fileURL: 账号受管目录内的本地文件地址。
    ///   - maximumPixelSize: ImageIO 下采样的最大像素边长，必须为正。
    /// - Returns: 有效缩略图；关闭、取消、目录不匹配或解码失败时为 nil。
    ///   同一请求的一个等待者取消不会直接取消其他等待者共享的解码任务。
    func thumbnail(fileURL: URL, maximumPixelSize: Int, kind: Kind = .image) async -> SendableImage? {
        guard fileURL.isFileURL else { return nil }
        let input = Key(path: fileURL.standardizedFileURL.path, maximumPixelSize: maximumPixelSize, kind: kind)
        let fileURL = Self.canonicalFileURL(fileURL)
        guard !isClosed, !Task.isCancelled, maximumPixelSize > 0, maximumPixelSize <= 2_048,
              fileURL.isFileURL,
              directories.contains(where: { fileURL.pathComponents.starts(with: $0.pathComponents) && fileURL.pathComponents.count > $0.pathComponents.count }) else { return nil }
        let key = Key(path: fileURL.path, maximumPixelSize: maximumPixelSize, kind: kind)
        // Only validated inputs receive an alias; bounded independently of pixels.
        if inputAliases.count >= maximumEntryCount, let oldest = inputAliases.keys.first { inputAliases[oldest] = nil }
        inputAliases[input] = key
        if let cached = images[key] {
            touch(key)
            return cached
        }
        if let existing = inFlight[key] {
            let result = await existing.value
            return isClosed || Task.isCancelled ? nil : result
        }
        while inFlight.count >= 2 {
            guard decodeWaiters.count < 16 else { return nil }
            let id = UUID(), signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            decodeWaiters[id] = signal.continuation
            for await _ in signal.stream { break }
            decodeWaiters[id] = nil; signal.continuation.finish()
            guard !isClosed, !Task.isCancelled else { return nil }
            if let cached = images[key] { touch(key); return cached }
            if let existing = inFlight[key] {
                let result = await existing.value
                return isClosed || Task.isCancelled ? nil : result
            }
        }
        let reservation = ((maximumPixelSize * 4 + 63) / 64) * 64 * maximumPixelSize
        while decodedBytes + reservedDecodeBytes + reservation > maximumDecodedBytes, let oldest = recency.first {
            recency.removeFirst(); images.removeValue(forKey: oldest)
            decodedBytes -= costs.removeValue(forKey: oldest) ?? 0
        }
        guard decodedBytes + reservedDecodeBytes + reservation <= maximumDecodedBytes else { return nil }
        reservedDecodeBytes += reservation
        defer { reservedDecodeBytes -= reservation }
        // The cache owns this shared decode, which must not inherit a view's
        // actor executor or cancellation. close() cancels and drains it.
        let decode = self.decode
        let task = Task.detached(priority: .utility) {
            if kind == .video { return await Self.decodeVideo(fileURL: fileURL, maximumPixelSize: maximumPixelSize) }
            return await decode(fileURL, maximumPixelSize)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight.removeValue(forKey: key)
        for waiter in decodeWaiters.values { waiter.yield(()) }
        guard !isClosed else { return nil }
        if let result {
            let cost = result.image.cgImageCompat.map { $0.bytesPerRow * $0.height } ?? reservation
            guard cost <= reservation else { return nil }
            images[key] = result
            costs[key] = cost
            decodedBytes += cost
            touch(key)
            while recency.count > maximumEntryCount, let oldest = recency.first {
                recency.removeFirst()
                images.removeValue(forKey: oldest)
                decodedBytes -= costs.removeValue(forKey: oldest) ?? 0
            }
        }
        return Task.isCancelled ? nil : result
    }

    nonisolated private static func decodeImage(fileURL: URL, maximumPixelSize: Int) async -> SendableImage? {
        guard !Task.isCancelled else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions) else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else { return nil }
        guard !Task.isCancelled else { return nil }
        return SendableImage(image: PlatformImage.from(cgImage: thumbnail))
    }

    nonisolated private static func canonicalFileURL(_ input: URL) -> URL {
        // URL resolution may leave a symlink unresolved when the final child
        // doesn't exist. Resolve the nearest existing ancestor first, so even
        // cache keys and test decoders cannot escape an allowed account root.
        var ancestor = input.standardizedFileURL, suffix: [String] = []
        while ancestor.path != "/", !FileManager.default.fileExists(atPath: ancestor.path) {
            suffix.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        var resolved = ancestor.resolvingSymlinksInPath()
        for component in suffix.reversed() { resolved.appendPathComponent(component) }
        return resolved
    }

    nonisolated private static func decodeVideo(fileURL: URL, maximumPixelSize: Int) async -> SendableImage? {
        guard !Task.isCancelled else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: fileURL))
        generator.maximumSize = CGSize(width: maximumPixelSize, height: maximumPixelSize)
        generator.appliesPreferredTrackTransform = true
        guard let frame = try? await generator.image(at: .zero), !Task.isCancelled else { return nil }
        return .init(image: PlatformImage.from(cgImage: frame.image))
    }

    private func touch(_ key: Key) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }
}

/// 保护隐私的安全链接卡片。
///
/// 渲染消息时绝不抓取远端网页、图片或站点图标；
