import Foundation
import IMCore

/// Authorized server-local files used only by the byte transport adapter.
/// File paths must never be serialized into a client response.
public protocol StagedMediaFile: Sendable {
    var fileURL: URL { get }
}

public protocol DownloadedMediaFile: Sendable {
    var byteCount: Int64 { get }
    func strongETag() async throws -> String
    /// Reads the already-authorized file, without resolving its pathname again.
    /// Returns at most 64 KiB; an empty chunk is permitted only at byteCount.
    func readChunk(offset: Int64, maximumBytes: Int) async throws -> Data
}

/// A staged upload can only be committed or discarded through its provider's
/// matching associated type. Implementations recheck the signed capability at commit.
public protocol LocalMediaByteServing: Sendable {
    associatedtype StagedUpload: StagedMediaFile
    associatedtype DownloadedObject: DownloadedMediaFile
    func beginUploadedObject(mediaID: MediaID, targetURL: URL, contentType: String,
                             declaredByteCount: Int64) async throws -> StagedUpload
    func commitUploadedObject(_ upload: StagedUpload, actualByteCount: Int64) async throws
    func discardUploadedObject(_ upload: StagedUpload) async
    func downloadedObject(mediaID: MediaID, targetURL: URL) async throws -> DownloadedObject
}

public enum LocalFilesystemMediaProviderError: Error, Equatable, Sendable {
    /// 提供方配置不合法。
    case invalidConfiguration
    /// 媒体标识不合法。
    case invalidMediaID
    /// 访问目标签名或格式不合法。
    case invalidTarget
    /// 实际字节数与声明不符。
    case byteCountMismatch
    /// 目标对象不存在或不可读。
    case objectUnavailable
}
