import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
import IMCore
import IMClientPlatform
import MediaRangeCore

/// One staging URL belongs to one account and one content digest. File operations
/// run on URLSessionMediaByteTransfer, including the journal read/modify/write.
struct VerifiedMediaRange: Sendable {
    struct Checkpoint: Codable {
        let manifest: ResourceChecksum
        var blocks: Set<Int>
    }

    let destination: URL
    let manifest: ResourceBlockManifest
    private var partial: URL { destination.appendingPathExtension("range-part") }
    private var journal: URL { destination.appendingPathExtension("range-journal") }

    private func exists(_ url: URL) throws -> Bool {
        let manager = FileManager.default
        do {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw RangeDownloadError.invalidJournal }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
    }

    private func checkpoint() throws -> Checkpoint {
        let empty = Checkpoint(manifest: manifest.digest, blocks: [])
        guard try exists(journal), try exists(partial) else { return empty }
        let file = try FileHandle(forReadingFrom: journal)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 8193), data.count <= 8192,
              let record = try? JSONDecoder().decode(Checkpoint.self, from: data),
              record.manifest == manifest.digest,
              record.blocks.allSatisfy({ manifest.blockChecksums.indices.contains($0) })
        else { return empty }
        return record
    }

    private func protect(_ url: URL) throws {
        var url = url, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
    }

    private func save(_ record: Checkpoint) throws {
        try JSONEncoder().encode(record).write(to: journal, options: .atomic)
        try protect(journal)
    }

    private func index(_ range: Range<Int64>) throws -> Int {
        guard range.lowerBound >= 0, range.lowerBound < manifest.byteCount,
              range.lowerBound % manifest.blockSize == 0,
              range.upperBound == min(range.lowerBound + manifest.blockSize, manifest.byteCount)
        else { throw RangeDownloadError.invalidRange }
        return Int(range.lowerBound / manifest.blockSize)
    }

    private func valid(_ data: Data, at index: Int) throws -> Bool {
        try ResourceChecksum(sha256WireBytes: Data(SHA256.hash(data: data))) == manifest.blockChecksums[index]
    }

    func read(_ range: Range<Int64>) throws -> Data? {
        let block = try index(range)
        let complete = try exists(destination)
        if !complete, try !checkpoint().blocks.contains(block) { return nil }
        let file = try FileHandle(forReadingFrom: complete ? destination : partial)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(range.lowerBound))
        if let bytes = try file.read(upToCount: range.count), bytes.count == range.count,
           try valid(bytes, at: block) { return bytes }
        if complete { throw ClientMediaTransferError.checksumMismatch }
        var record = try checkpoint()
        record.blocks.remove(block)
        try save(record)
        return nil
    }

    func commit(_ data: Data, range: Range<Int64>) throws {
        let block = try index(range)
        guard data.count == range.count, try valid(data, at: block) else { throw ClientMediaTransferError.checksumMismatch }
        try Task.checkCancellation()
        guard try !exists(destination) else { return }
        var record = try checkpoint()
        let manager = FileManager.default
        if try !exists(partial) {
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard manager.createFile(atPath: partial.path, contents: nil) else { throw ClientMediaTransferError.fileSystemFailure }
            try protect(partial)
        }
        let file = try FileHandle(forUpdating: partial)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(range.lowerBound))
        try file.write(contentsOf: data)
        try file.synchronize()
        record.blocks.insert(block)
        try save(record)
    }

    func missing() throws -> [Range<Int64>] {
        if try hasCompletedFile() { return [] }
        let coverage = try checkpoint().blocks.map { index in
            let start = Int64(index) * manifest.blockSize
            return ValidFragment(start: UInt64(start), end: UInt64(min(start + manifest.blockSize, manifest.byteCount)))
        }
        return FragmentSet(coverage).missing(in: 0..<UInt64(manifest.byteCount)).map {
            Int64($0.lowerBound)..<Int64($0.upperBound)
        }
    }

    /// Called only for an account-owned staging reservation. A crash may have
    /// left a complete object here before its publication transaction committed.
    func recoverStaging() throws {
        guard try exists(destination) else { return }
        do {
            if try hasCompletedFile() { return }
        } catch ClientMediaTransferError.checksumMismatch {
            // Reuse valid blocks from the damaged file below.
        } catch ClientMediaTransferError.byteCountMismatch {
            // A truncated final file may still have multiple complete blocks.
        }
        guard try !exists(partial) else { throw RangeDownloadError.invalidJournal }
        try FileManager.default.moveItem(at: destination, to: partial)
        let file = try FileHandle(forUpdating: partial)
        defer { try? file.close() }
        if try file.seekToEnd() > UInt64(manifest.byteCount) {
            try file.truncate(atOffset: UInt64(manifest.byteCount))
        }
        try file.seek(toOffset: 0)
        var record = Checkpoint(manifest: manifest.digest, blocks: [])
        for block in manifest.blockChecksums.indices {
            try Task.checkCancellation()
            let start = Int64(block) * manifest.blockSize
            let count = Int(min(manifest.byteCount - start, manifest.blockSize))
            guard let data = try file.read(upToCount: count), data.count == count else { break }
            if try valid(data, at: block) { record.blocks.insert(block) }
        }
        try file.synchronize()
        try save(record)
    }

    func hasCompletedFile() throws -> Bool {
        guard try exists(destination) else { return false }
        guard try ResourceFileDigest.sha256(fileURL: destination, expectedByteCount: manifest.byteCount) == manifest.checksum.value
        else { throw ClientMediaTransferError.checksumMismatch }
        return true
    }

    func publish() throws {
        guard try missing().isEmpty,
              try ResourceFileDigest.sha256(fileURL: partial, expectedByteCount: manifest.byteCount) == manifest.checksum.value
        else { throw ClientMediaTransferError.checksumMismatch }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial, to: destination)
        try? FileManager.default.removeItem(at: journal)
    }
}

extension URLSessionMediaByteTransfer {
    func recoverStaging(target: ClientMediaTransferTarget, destination: URL) throws {
        guard let manifest = target.blockManifest else { return }
        try VerifiedMediaRange(destination: destination.standardizedFileURL, manifest: manifest).recoverStaging()
    }

    func missingRanges(target: ClientMediaTransferTarget, destination: URL) throws -> [Range<Int64>] {
        guard target.byteRange == nil, let manifest = target.blockManifest else { throw ClientMediaTransferError.invalidTarget }
        return try VerifiedMediaRange(destination: destination.standardizedFileURL, manifest: manifest).missing()
    }

    /// The system inbox is private until its exact range and each block pass
    /// verification. Recovery uses the current whole-object grant, never an
    /// expired signed URL from the native task.
    func commitBackground(target: ClientMediaTransferTarget, range: ResourceByteRange, destination: URL, inbox: URL) async throws {
        guard target.byteRange == nil, target.expiresAt > Date(), let manifest = target.blockManifest,
              manifest.containsWholeBlocks(range), inbox.isFileURL, destination.isFileURL
        else { throw ClientMediaTransferError.invalidTarget }
        let file = VerifiedMediaRange(destination: destination.standardizedFileURL, manifest: manifest)
        let input = try FileHandle(forReadingFrom: inbox)
        defer { try? input.close() }
        guard try input.seekToEnd() == UInt64(range.byteCount) else { throw ClientMediaTransferError.byteCountMismatch }
        try input.seek(toOffset: 0)
        var start = range.lowerBound
        while start <= range.upperBound {
            try Task.checkCancellation()
            let end = min(start + manifest.blockSize, range.upperBound + 1)
            guard let data = try input.read(upToCount: Int(end - start)), data.count == Int(end - start)
            else { throw ClientMediaTransferError.byteCountMismatch }
            try file.commit(data, range: start..<end)
            start = end
        }
    }

    func readVerified(target: ClientMediaTransferTarget, destination: URL, range: Range<Int64>,
                      consume: @Sendable (Data) async throws -> Void) async throws {
        guard let manifest = target.blockManifest, manifest.byteCount == target.expectedByteCount,
              manifest.checksum == target.checksum, target.expiresAt > Date(), destination.isFileURL
        else { throw ClientMediaTransferError.invalidTarget }
        let file = VerifiedMediaRange(destination: destination.standardizedFileURL, manifest: manifest)
        guard !rebuilding.contains(file.destination) else { throw RangeDownloadError.rangeUnsupported }
        try await coordinator.read(file.destination, range: range, length: manifest.byteCount, blockSize: manifest.blockSize,
            load: { interval in
                try await self.block(file: file, target: target, range: interval)
            }, consume: consume)
    }

    private func block(file: VerifiedMediaRange, target: ClientMediaTransferTarget, range: Range<Int64>) async throws -> Data {
        try Task.checkCancellation()
        guard target.expiresAt > Date() else { throw ClientMediaTransferError.targetExpired }
        if let bytes = try file.read(range) { return bytes }
        var request = URLRequest(url: target.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: min(120, target.expiresAt.timeIntervalSinceNow))
        try target.networkConstraints.apply(to: &request)
        request.httpMethod = "GET"
        for (name, value) in target.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let buffer = Lock(initialState: Data())
        let result = try await transport.stream(request, maximumBytes: Int64(range.count), receiveResponse: { response in
            switch response.statusCode {
            case 401, 403: throw ClientMediaTransferError.targetExpired
            case 200 where range == 0..<target.expectedByteCount:
                guard response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity" == "identity",
                      response.expectedContentLength < 0 || response.expectedContentLength == target.expectedByteCount
                else { throw RangeDownloadError.invalidRange }
            case 200: throw RangeDownloadError.rangeUnsupported
            case 416: throw RangeDownloadError.versionChanged
            case 206:
                try PartialResponse.validate(status: 206, contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                    contentEncoding: response.value(forHTTPHeaderField: "Content-Encoding"),
                    contentLength: response.expectedContentLength < 0 ? nil : response.expectedContentLength,
                    requested: range, total: target.expectedByteCount)
            default: throw HTTPFailure.status(response, service: "mediaProvider")
            }
        }, consume: { data in
            try buffer.withLock {
                guard data.count <= range.count - $0.count else { throw RangeDownloadError.responseTooLarge }
                $0.append(data)
            }
        })
        result.record()
        try Task.checkCancellation()
        let bytes = buffer.withLock { $0 }
        try file.commit(bytes, range: range)
        return bytes
    }

    private func downloadWhole(target: ClientMediaTransferTarget, file: VerifiedMediaRange) async throws {
        let destination = file.destination
        rebuilding.insert(destination)
        defer { rebuilding.remove(destination) }
        await coordinator.invalidate(destination)
        try Task.checkCancellation()
        guard target.expiresAt > Date() else { throw ClientMediaTransferError.targetExpired }
        var request = URLRequest(url: target.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: min(60, target.expiresAt.timeIntervalSinceNow))
        try target.networkConstraints.apply(to: &request)
        request.httpMethod = "GET"
        for (name, value) in target.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let sink = Lock(initialState: (offset: Int64(0), buffer: Data()))
        let total = target.expectedByteCount
        let result = try await transport.stream(request, maximumBytes: total, receiveResponse: { response in
            switch response.statusCode {
            case 401, 403: throw ClientMediaTransferError.targetExpired
            case 200: break
            default: throw HTTPFailure.status(response, service: "mediaProvider")
            }
            guard response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity" == "identity",
                  response.expectedContentLength < 0 || response.expectedContentLength == total
            else { throw RangeDownloadError.invalidRange }
        }, consume: { data in
            try sink.withLock { state in
                var index = data.startIndex
                while index < data.endIndex {
                    guard state.offset < total else { throw RangeDownloadError.responseTooLarge }
                    let count = Int(min(total - state.offset, file.manifest.blockSize))
                    let stop = min(index + count - state.buffer.count, data.endIndex)
                    state.buffer.append(data[index..<stop])
                    index = stop
                    if state.buffer.count == count {
                        let end = state.offset + Int64(count)
                        try file.commit(state.buffer, range: state.offset..<end)
                        state.offset = end
                        state.buffer.removeAll(keepingCapacity: true)
                    }
                }
            }
        })
        result.record()
        guard sink.withLock({ $0.offset == total }) else { throw ClientMediaTransferError.byteCountMismatch }
    }

    func completeVerified(target: ClientMediaTransferTarget, destination: URL, manifest: ResourceBlockManifest) async throws {
        let file = VerifiedMediaRange(destination: destination, manifest: manifest)
        let progress = ResourceDownloadProgressRequest(context: ResourceDownloadProgressScope.context)
        try progress.begin(expectedBytes: manifest.byteCount)
        defer { progress.end() }
        let missing = try file.missing()
        try progress.consume(byteCount: Int(manifest.byteCount) - missing.reduce(0) { $0 + $1.count })
        // Resume from authenticated blocks only. Revalidate disk data so a damaged
        // checkpoint causes a repair of one block, not an endless publish retry.
        var offset: Int64 = 0
        while offset < manifest.byteCount {
            let end = min(offset + manifest.blockSize, manifest.byteCount)
            let advances = missing.contains { $0.contains(offset) }
            do {
                try await readVerified(target: target, destination: destination, range: offset..<end) { data in
                    if advances { try progress.consume(byteCount: data.count) }
                }
            } catch RangeDownloadError.rangeUnsupported {
                try await downloadWhole(target: target, file: file)
                break
            }
            offset = end
        }
        try file.publish()
    }
}
