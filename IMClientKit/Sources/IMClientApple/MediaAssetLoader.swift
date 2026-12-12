#if canImport(AVFoundation) && canImport(UniformTypeIdentifiers)
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import IMClientRuntime

/// AVFoundation sees only a random per-player URL. All delegate calls, request
/// mutations and cancellation happen on the same queue. File I/O is actor-owned.
@MainActor
public final class MediaAssetLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    public let asset: AVURLAsset
    private let session: ResourcePlaybackSession
    private let type: UTType
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stopped = false

    public init(session: ResourcePlaybackSession, contentType: String) throws {
        guard let type = UTType(mimeType: contentType),
              let url = URL(string: "im-media://play/\(UUID().uuidString)") else {
            throw URLError(.cannotDecodeContentData)
        }
        self.type = type
        self.session = session
        asset = AVURLAsset(url: url.appendingPathExtension(type.preferredFilenameExtension ?? "bin"))
        super.init()
        asset.resourceLoader.setDelegate(self, queue: .main)
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !stopped, request.request.url == asset.url else { return false }
        let length = session.byteCount
        if let info = request.contentInformationRequest {
            info.contentType = type.identifier
            info.contentLength = length
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        let start = max(data.currentOffset, data.requestedOffset)
        guard data.requestedOffset >= 0, start <= length, data.requestedLength >= 0 else {
            request.finishLoading(with: URLError(.badServerResponse))
            return true
        }
        let end = data.requestsAllDataToEndOfResource ? length :
            data.requestedOffset + min(length - data.requestedOffset, Int64(data.requestedLength))
        guard start <= end else {
            request.finishLoading(with: URLError(.badServerResponse))
            return true
        }
        let id = ObjectIdentifier(request)
        let response = Response(request)
        requests[id] = Task { [weak self, session] in
            defer { self?.requests[id] = nil }
            do {
                try await session.read(start..<end) { bytes in try await response.send(bytes) }
                response.finish(nil)
            } catch { response.finish(error) }
        }
        return true
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
        asset.cancelLoading()
        asset.resourceLoader.setDelegate(nil, queue: nil)
        Task { [session] in await session.close() }
    }

    @MainActor
    private final class Response {
        let request: AVAssetResourceLoadingRequest
        init(_ request: AVAssetResourceLoadingRequest) { self.request = request }
        func send(_ data: Data) throws {
            try Task.checkCancellation()
            guard !request.isCancelled, !request.isFinished else { throw CancellationError() }
            request.dataRequest?.respond(with: data)
        }
        func finish(_ error: (any Error)?) {
            guard !request.isCancelled, !request.isFinished else { return }
            if let error { request.finishLoading(with: error) } else { request.finishLoading() }
        }
    }
}
#endif
