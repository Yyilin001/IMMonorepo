import Foundation
import IMClientKit
import IMCore
import UIKit

/// 只保存已成功读取的展示缩略图。媒体 ID 来自当前账号的资料目录，不包含下载凭据。
actor LocalAvatarStorage {
    let store: GRDBLocalSyncStore
    init(_ store: GRDBLocalSyncStore) { self.store = store }

    func read(_ id: MediaID) async -> SendableImage? {
        guard let data = try? await store.localAvatarThumbnail(id),
              let image = UIImage(data: data) else { return nil }
        return .init(image: image.preparingForDisplay() ?? image)
    }

    func save(_ image: SendableImage, id: MediaID) async {
        guard !Task.isCancelled, let data = image.image.pngData(), !Task.isCancelled else { return }
        try? await store.saveLocalAvatarThumbnail(data, mediaID: id)
    }
}

@MainActor
final class LocalAvatarImages {
    private let storage: LocalAvatarStorage?
    private let images = NSCache<NSString, UIImage>()
    private var writes: [MediaID: Task<Void, Never>] = [:]
    private var closed = false

    init(store: GRDBLocalSyncStore?) {
        storage = store.map(LocalAvatarStorage.init)
        images.countLimit = 256
        images.totalCostLimit = 16 * 1024 * 1024
    }

    func cached(_ id: MediaID) -> SendableImage? {
        images.object(forKey: id.rawValue as NSString).map { .init(image: $0) }
    }

    private func insert(_ image: SendableImage, id: MediaID) {
        let pixels = image.image.cgImage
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
            await storage.save(image, id: id)
            self?.writes[id] = nil
        }
    }

    func close() async {
        closed = true
        images.removeAllObjects()
        for task in writes.values { await task.value }
    }
}
