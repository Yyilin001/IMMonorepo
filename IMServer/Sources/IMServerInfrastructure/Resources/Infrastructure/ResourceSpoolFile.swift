import Crypto
import Foundation
import IMServerApplication

/// Private bounded disk staging for providers which must verify bytes before publication.
struct ResourceSpoolFile: Sendable {
    let url: URL
    let sha256: Data

    static func create(bytes: ResourceByteStream, byteCount: Int64) async throws -> Self {
        guard byteCount > 0, byteCount <= 256 * 1_024 * 1_024 else { throw ResourceProviderError.integrityMismatch }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("im-resource-spool-" + UUID().uuidString)
        let url = directory.appendingPathComponent("body")
        let handle = try await runCancellableBlockingIO {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                try Data().write(to: url, options: .withoutOverwriting)
                return try FileHandle(forWritingTo: url)
            } catch { try? FileManager.default.removeItem(at: directory); throw error }
        }
        do {
            var count: Int64 = 0
            var hash = SHA256()
            while let chunk = try await bytes.next() {
                guard !chunk.isEmpty, Int64(chunk.count) <= byteCount - count else { throw ResourceProviderError.integrityMismatch }
                count += Int64(chunk.count); hash.update(data: chunk)
                try await runCancellableBlockingIO { try handle.write(contentsOf: chunk) }
            }
            guard count == byteCount else { throw ResourceProviderError.integrityMismatch }
            try await runCancellableBlockingIO { try handle.close() }
            return .init(url: url, sha256: Data(hash.finalize()))
        } catch {
            await runCancellableBlockingIO { try? handle.close(); try? FileManager.default.removeItem(at: directory) }
            throw error
        }
    }
    func stream() async throws -> ResourceByteStream {
        let url = url
        let reader = try await runCancellableBlockingIO { try SpoolReader(url: url) }
        return .init { try await reader.next() }
    }
    func remove() async {
        let directory = url.deletingLastPathComponent()
        await runCancellableBlockingIO { try? FileManager.default.removeItem(at: directory) }
    }
}

private actor SpoolReader {
    let handle: FileHandle
    var reading = false
    init(url: URL) throws { handle = try FileHandle(forReadingFrom: url) }
    deinit { try? handle.close() }
    func next() async throws -> Data? {
        guard !reading else { throw ResourceProviderError.preconditionFailed }
        reading = true
        defer { reading = false }
        let handle = handle
        return try await runCancellableBlockingIO {
            let bytes = try handle.read(upToCount: 65_536)
            return bytes?.isEmpty == false ? bytes : nil
        }
    }
}
