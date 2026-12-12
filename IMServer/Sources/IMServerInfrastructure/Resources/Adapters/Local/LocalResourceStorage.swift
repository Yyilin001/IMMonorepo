import IMCore
import IMServerApplication
import IMServerContracts
import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Deterministic private local adapter. Unique immutable keys and permanent delete fences
/// provide exact-version semantics without a vendor version API.
public struct LocalResourceStorage: RangeReadableStorage {
    public let binding: StorageBinding
    private let root: URL
    public init(root: URL, binding: StorageBinding) throws {
        guard root.isFileURL else { throw ResourceProviderError.configurationInvalid }
        self.root = root.standardizedFileURL; self.binding = binding
    }
    static func stream(file: URL) async throws -> ResourceByteStream {
        let input = try await PinnedLocalMediaFile.blocking { try PinnedLocalMediaFile(file: file) }
        return input.stream()
    }
    public func allocate(placementID: UUID = UUID()) throws -> StoredObjectReference {
        try .init(placementID: placementID, binding: binding, handle: Data(placementID.uuidString.lowercased().utf8))
    }
    private func url(_ reference: StoredObjectReference) throws -> URL {
        guard reference.binding == binding, reference.formatVersion == 1,
              String(data: reference.handle, encoding: .utf8) == reference.placementID.uuidString.lowercased()
        else { throw ResourceProviderError.configurationInvalid }
        return root.appendingPathComponent(reference.placementID.uuidString.lowercased())
    }
    public func inspect(_ reference: StoredObjectReference) async throws -> StoredObjectFacts {
        let file = try url(reference)
        return try await PinnedLocalMediaFile.blocking {
            try Self.withLock(file) {
                try Self.requireNotDeleted(file)
                let input = try Self.openResource(file)
                return try .init(reference: reference, byteCount: input.byteCount, sha256: input.digest())
            }
        }
    }
    public func read(_ reference: StoredObjectReference) async throws -> ResourceByteStream {
        let file = try url(reference)
        let input = try await PinnedLocalMediaFile.blocking {
            try Self.withLock(file) {
                try Self.requireNotDeleted(file)
                return try Self.openResource(file)
            }
        }
        return input.stream()
    }
    public func read(_ facts: StoredObjectFacts, range: Range<Int64>) async throws -> ResourceByteStream {
        let file = try url(facts.reference)
        let input = try await PinnedLocalMediaFile.blocking {
            try Self.withLock(file) {
                try Self.requireNotDeleted(file)
                return try Self.openResource(file)
            }
        }
        guard input.byteCount == facts.byteCount, range.lowerBound >= 0, range.upperBound <= input.byteCount
        else { throw ResourceProviderError.integrityMismatch }
        return input.stream(range: range)
    }
    public func write(_ reference: StoredObjectReference, byteCount: Int64, sha256: Data, bytes: ResourceByteStream) async throws -> StoredObjectFacts {
        guard byteCount > 0, sha256.count == 32 else { throw ResourceProviderError.integrityMismatch }
        let file = try url(reference)
        let temporary = file.appendingPathExtension(UUID().uuidString + ".partial")
        let writer = try await runCancellableBlockingIO {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return try LocalResourceWriter(file: temporary)
        }
        do {
            var count: Int64 = 0
            var hash = SHA256()
            var blocks = byteCount <= ResourceBlockManifest.maximumByteCount ? ResourceBlockHasher() : nil
            while let chunk = try await bytes.next() {
                guard !chunk.isEmpty, Int64(chunk.count) <= byteCount - count else { throw ResourceProviderError.integrityMismatch }
                count += Int64(chunk.count); hash.update(data: chunk)
                try blocks?.update(chunk)
                try await writer.append(chunk)
            }
            guard count == byteCount, Data(hash.finalize()) == sha256 else { throw ResourceProviderError.integrityMismatch }
            try await writer.finish()
            try await runCancellableBlockingIO {
                try Self.withLock(file) {
                    guard !FileManager.default.fileExists(atPath: file.appendingPathExtension("deleted").path) else { throw ResourceProviderError.preconditionFailed }
                    if FileManager.default.fileExists(atPath: file.path) {
                        guard (try? ForwardMediaFileIO.digest(file, byteCount: byteCount)) == sha256 else { throw ResourceProviderError.integrityMismatch }
                    } else {
                        // All publishers and deleters share this object lock. A same-directory
                        // rename publishes one link without leaving a second alias after a crash.
                        guard rename(temporary.path, file.path) == 0 else {
                            throw POSIXError(.init(rawValue: errno) ?? .EIO)
                        }
                        try ForwardMediaFileIO.syncDirectory(file.deletingLastPathComponent())
                    }
                }
            }
            await writer.discard()
            return try .init(reference: reference, byteCount: byteCount, sha256: sha256,
                blockManifest: blocks?.manifest(verifiedChecksum: .init(sha256WireBytes: sha256)))
        } catch {
            await writer.discard()
            throw error
        }
    }
    public func delete(_ reference: StoredObjectReference) async throws {
        let file = try url(reference)
        try await runCancellableBlockingIO {
            try Self.withLock(file) {
                let tombstone = file.appendingPathExtension("deleted")
                if !FileManager.default.fileExists(atPath: tombstone.path) {
                    try Data().write(to: tombstone, options: .withoutOverwriting)
                }
                try ForwardMediaFileIO.syncDirectory(file.deletingLastPathComponent())
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                try ForwardMediaFileIO.syncDirectory(file.deletingLastPathComponent())
            }
        }
    }
    private static func openResource(_ file: URL) throws -> PinnedLocalMediaFile {
        do { return try PinnedLocalMediaFile(file: file) }
        catch is LocalFilesystemMediaProviderError { throw ResourceProviderError.notFound }
    }
    private static func requireNotDeleted(_ file: URL) throws {
        var attributes = stat()
        guard lstat(file.appendingPathExtension("deleted").path, &attributes) < 0 else {
            throw ResourceProviderError.notFound
        }
        guard errno == ENOENT else { throw ResourceProviderError.temporarilyUnavailable }
    }
    private static func withLock<T>(_ file: URL, body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ResourceProviderError.temporarilyUnavailable }
        defer { _ = close(directory) }
        let fd = (file.lastPathComponent + ".lock").withCString { name in
            let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            let created = openat(directory, name, flags | O_CREAT | O_EXCL, 0o600)
            guard created < 0 else { return created }
            // Another publisher may create the permanent lock concurrently. Open
            // that entry without creation; never replace it or follow a link.
            guard errno == EEXIST || errno == ENOENT else { return Int32(-1) }
            return openat(directory, name, flags)
        }
        guard fd >= 0 else { throw ResourceProviderError.temporarilyUnavailable }
        defer { _ = close(fd) }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_nlink == 1 else { throw ResourceProviderError.temporarilyUnavailable }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw ResourceProviderError.temporarilyUnavailable }
            try Task.checkCancellation()
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
}

private actor LocalResourceWriter {
    private let file: URL
    private let handle: FileHandle
    init(file: URL) throws {
        try Data().write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        self.file = file; handle = try FileHandle(forWritingTo: file)
    }
    func append(_ data: Data) async throws {
        let handle = self.handle
        try await runCancellableBlockingIO { try handle.write(contentsOf: data) }
    }
    func finish() async throws {
        let handle = self.handle
        try await runCancellableBlockingIO { try handle.synchronize(); try handle.close() }
    }
    func discard() async {
        let handle = self.handle; let file = self.file
        await runCancellableBlockingIO { try? handle.close(); try? FileManager.default.removeItem(at: file) }
    }
}
