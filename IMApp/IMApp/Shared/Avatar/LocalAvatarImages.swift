import Foundation
import IMClientKit
import IMCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 只保存已成功读取的展示缩略图。媒体 ID 来自当前账号的资料目录，不包含下载凭据。
actor LocalAvatarStorage {
    let store: GRDBLocalSyncStore
    init(_ store: GRDBLocalSyncStore) { self.store = store }

    func read(_ id: MediaID) async -> SendableImage? {
        guard let data = try? await store.localAvatarThumbnail(id),
              let image = PlatformImage(data: data) else { return nil }
        #if canImport(UIKit)
        return .init(image: image.preparingForDisplay() ?? image)
        #else
        return .init(image: image)
        #endif
    }

    func save(_ image: SendableImage, id: MediaID) async -> Data? {
        guard !Task.isCancelled, let data = image.image.pngDataCompat(), !Task.isCancelled, data.count <= 256 * 1024 else { return nil }
        try? await store.saveLocalAvatarThumbnail(data, mediaID: id)
        return data
    }
}

@MainActor
final class LocalAvatarImages {
    private let storage: LocalAvatarStorage?
    private let images = NSCache<NSString, PlatformImage>()
    private var writes: [MediaID: Task<Void, Never>] = [:]
    private var closed = false
    private var compressed: [MediaID: Data] = [:]
    private var order: [MediaID] = []
    private var bytes = 0

    func prepare() async throws {
        guard let storage else { return }
        let entries = try await storage.store.localAvatarData()
        guard !closed else { return }
        for (id, data) in entries { keep(data, id: id) }
    }

    private func keep(_ data: Data, id: MediaID) {
        guard !closed, compressed[id] == nil else { return }
        compressed[id] = data
        order.append(id)
        bytes += data.count
        while bytes > 32 * 1024 * 1024 {
            bytes -= compressed.removeValue(forKey: order.removeFirst())?.count ?? 0
        }
    }

    func groupIDs() async throws -> [RoomID: MediaID]? {
        try await storage?.store.localGroupAvatarIDs()
    }

    init(store: GRDBLocalSyncStore?) {
        storage = store.map(LocalAvatarStorage.init)
        images.countLimit = 256
        images.totalCostLimit = 16 * 1024 * 1024
    }

    func cached(_ id: MediaID) -> SendableImage? {
        guard !closed else { return nil }
        if let image = images.object(forKey: id.rawValue as NSString) { return .init(image: image) }
        // UIImage 保留压缩源，像素按需解码。内存缓存被淘汰时也无需先显示占位。
        guard let data = compressed[id], let image = PlatformImage(data: data) else { return nil }
        let value = SendableImage(image: image)
        insert(value, id: id)
        return value
    }

    private func insert(_ image: SendableImage, id: MediaID) {
        let pixels = image.image.cgImageCompat
        images.setObject(image.image, forKey: id.rawValue as NSString,
                         cost: (pixels?.bytesPerRow ?? 0) * (pixels?.height ?? 0))
    }

    func load(_ id: MediaID) async -> SendableImage? {
        if let image = cached(id) { return image }
        guard let image = await storage?.read(id), !closed, !Task.isCancelled else { return nil }
        if let current = cached(id) { return current }
        insert(image, id: id)
        return image
    }

    func remember(_ image: SendableImage, id: MediaID) {
        guard !closed, cached(id) == nil else { return }
        insert(image, id: id)
        guard let storage, writes[id] == nil else { return }
        writes[id] = Task { [weak self] in
            if let data = await storage.save(image, id: id) { self?.keep(data, id: id) }
            self?.writes[id] = nil
        }
    }

    func close() async {
        closed = true
        compressed.removeAll(); order.removeAll(); bytes = 0
        images.removeAllObjects()
        for task in writes.values { await task.value }
    }
}
