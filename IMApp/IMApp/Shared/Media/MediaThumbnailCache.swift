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
/// 只接受当前账号持久和缓存根内的本地文件。同一类型、尺寸与路径共享解码。
/// 最多缓存 256 项和 32 MiB 像素，按设备并发 2 到 4 个任务，最多 16 个排队请求。
/// 解码不在 MainActor 执行。关闭等待任务并拒绝迟到结果，避免旧图片重新进入缓存。
actor LocalMediaThumbnailCache {
    enum Kind: Hashable, Sendable { case image, video }
    enum Priority: Sendable { case visible, prefetch }
    private typealias DecodeTask = Task<SendableImage?, Never>
    private let maximumConcurrentDecodes: Int
    typealias Decoder = @Sendable (URL, Int) async -> SendableImage?
    private let directories: [URL]
    private let decode: Decoder
    private var isClosed = false

    init(directories: [URL], maximumConcurrentDecodes: Int = ProcessInfo.processInfo.activeProcessorCount / 2,
         decode: @escaping Decoder = LocalMediaThumbnailCache.decodeImage) {
        self.directories = directories.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        self.maximumConcurrentDecodes = min(4, max(2, maximumConcurrentDecodes))
        self.decode = decode
    }

    /// 终止缓存，释放已存图片并取消、等待解码任务。
    ///
    /// ImageIO 同步解码未必立即响应取消；结束后的结果不会重新缓存或返回给旧调用者。
    func close() async {
        isClosed = true
        for waiter in decodeWaiters { waiter.continuation.resume(returning: nil) }
        decodeWaiters.removeAll()
        images.removeAll(); inputAliases.removeAll()
        costs.removeAll(); decodedBytes = 0
        recency.removeAll()
        let tasks = inFlight.values.map(\.task)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
        inFlight.removeAll()
    }

    private struct Key: Hashable, Sendable {
        let path: String
        let maximumPixelSize: Int
        let kind: Kind

        var isSmallImage: Bool { kind == .image && maximumPixelSize <= MediaImagePreviewSize.thumbnail.rawValue }
        var reservation: Int { ((maximumPixelSize * 4 + 63) / 64) * 64 * maximumPixelSize }
    }

    private struct DecodeWaiter {
        let id: UUID
        let key: Key
        let priority: Priority
        let continuation: CheckedContinuation<DecodeTask?, Never>

        var rank: Int {
            switch priority {
            case .visible: key.isSmallImage ? 0 : 1
            case .prefetch: key.isSmallImage ? 2 : 3
            }
        }
    }

    private let maximumEntryCount = 256
    private let maximumDecodedBytes = 32 * 1_024 * 1_024
    private var decodedBytes = 0
    private var reservedDecodeBytes = 0
    private var costs: [Key: Int] = [:]
    private var images: [Key: SendableImage] = [:]
    private var inputAliases: [Key: Key] = [:]
    private var recency: [Key] = []
    private var inFlight: [Key: (task: DecodeTask, priority: Priority)] = [:]
    private var decodeWaiters: [DecodeWaiter] = []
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
    ///   - priority: 可见内容优先。后台预读只占用一个解码位置。
    /// - Returns: 有效缩略图；关闭、取消、目录不匹配或解码失败时为 nil。
    ///   同一请求的一个等待者取消不会直接取消其他等待者共享的解码任务。
    func thumbnail(fileURL: URL, maximumPixelSize: Int, kind: Kind = .image, priority: Priority = .visible) async -> SendableImage? {
        guard !isClosed, !Task.isCancelled, fileURL.isFileURL, (1...2_048).contains(maximumPixelSize) else { return nil }
        let input = Key(path: fileURL.standardizedFileURL.path, maximumPixelSize: maximumPixelSize, kind: kind)
        let fileURL = Self.canonicalFileURL(fileURL)
        guard fileURL.isFileURL,
              directories.contains(where: { fileURL.pathComponents.starts(with: $0.pathComponents) && fileURL.pathComponents.count > $0.pathComponents.count }) else { return nil }
        let key = Key(path: fileURL.path, maximumPixelSize: maximumPixelSize, kind: kind)
        // Only validated inputs receive an alias; bounded independently of pixels.
        if inputAliases.count >= maximumEntryCount, let oldest = inputAliases.keys.first { inputAliases[oldest] = nil }
        inputAliases[input] = key
        if let cached = images[key] {
            touch(key)
            return cached
        }
        let task: DecodeTask
        if let existing = inFlight[key] {
            task = existing.task
        } else if canStart(key, priority: priority) {
            task = startDecode(key, priority: priority)
        } else {
            guard let admitted = await waitForDecode(key, priority: priority) else { return nil }
            task = admitted
        }
        // Keep the caller's file lease alive until the shared decoder stops reading.
        let result = await task.value
        return isClosed || Task.isCancelled ? nil : result
    }

    private func canStart(_ key: Key, priority: Priority) -> Bool {
        guard inFlight.count < maximumConcurrentDecodes else { return false }
        if priority == .prefetch, inFlight.values.contains(where: { $0.priority == .prefetch }) { return false }
        let remainingBytes = maximumDecodedBytes - reservedDecodeBytes - key.reservation
        if key.isSmallImage { return remainingBytes >= 0 }
        // Keep one slot and enough bytes for a visible 320 px image, even
        // when full-size images or video frames arrive first.
        let side = MediaImagePreviewSize.thumbnail.rawValue
        return remainingBytes >= side * side * 4 &&
            inFlight.keys.lazy.filter { !$0.isSmallImage }.count < min(2, maximumConcurrentDecodes - 1)
    }

    private func waitForDecode(_ key: Key, priority: Priority) async -> DecodeTask? {
        if decodeWaiters.count >= 16 {
            guard priority == .visible,
                  let index = decodeWaiters.lastIndex(where: { $0.priority == .prefetch }) else { return nil }
            decodeWaiters.remove(at: index).continuation.resume(returning: nil)
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                decodeWaiters.append(.init(id: id, key: key, priority: priority, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = decodeWaiters.firstIndex(where: { $0.id == id }) {
            decodeWaiters.remove(at: index).continuation.resume(returning: nil)
        }
    }

    private func startDecode(_ key: Key, priority: Priority) -> DecodeTask {
        while decodedBytes + reservedDecodeBytes + key.reservation > maximumDecodedBytes, !recency.isEmpty {
            let index = recency.firstIndex { !$0.isSmallImage } ?? 0
            let oldest = recency.remove(at: index)
            images.removeValue(forKey: oldest)
            decodedBytes -= costs.removeValue(forKey: oldest) ?? 0
        }
        reservedDecodeBytes += key.reservation
        // The cache owns this shared decode, which must not inherit a view's
        // actor executor or cancellation. close() cancels and drains it.
        let decode = self.decode
        let task = Task.detached(priority: priority == .visible ? .userInitiated : .utility) {
            let fileURL = URL(fileURLWithPath: key.path, isDirectory: false)
            let result: SendableImage?
            switch key.kind {
            case .video: result = await Self.decodeVideo(fileURL: fileURL, maximumPixelSize: key.maximumPixelSize)
            case .image: result = await decode(fileURL, key.maximumPixelSize)
            }
            return await self.finishDecode(key, result: result)
        }
        inFlight[key] = (task, priority)
        // A visible request may promote an already queued prefetch. All
        // readers of this key join the same task instead of racing for slots.
        decodeWaiters.removeAll { waiter in
            guard waiter.key == key else { return false }
            waiter.continuation.resume(returning: task)
            return true
        }
        return task
    }

    private func finishDecode(_ key: Key, result: SendableImage?) -> SendableImage? {
        inFlight.removeValue(forKey: key)
        reservedDecodeBytes -= key.reservation
        guard !isClosed else { return nil }
        defer {
            while let next = decodeWaiters.filter({ canStart($0.key, priority: $0.priority) }).min(by: { $0.rank < $1.rank }) {
                _ = startDecode(next.key, priority: next.priority)
            }
        }
        if let result {
            let cost = result.image.cgImageCompat.map { $0.bytesPerRow * $0.height } ?? key.reservation
            guard cost <= key.reservation else { return nil }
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
        return result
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
