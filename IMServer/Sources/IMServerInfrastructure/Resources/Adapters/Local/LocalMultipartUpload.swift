import IMServerApplication
import IMServerContracts
import Foundation
import Crypto
import IMCore

extension LocalResourceUploadTransport: MultipartUploadTransport, BackgroundUploadTransport {
    public var maximumParts: Int { 32 }
    private static let partBytes: Int64 = 8 * 1_024 * 1_024
    private func partCount(_ count: Int64) throws -> Int {
        guard count > 0, count <= capabilities.maximumBytes else { throw ResourceProviderError.unsupportedCapability }
        return Int((count + Self.partBytes - 1) / Self.partBytes)
    }
    private func partID(mediaID: MediaID, checksum: ResourceChecksum, number: Int) -> MediaID {
        let digest = SHA256.hash(data: Data("local-part-v1|\(mediaID.rawValue)|\(checksum.value)|\(number)".utf8))
        let bytes = Array(digest.prefix(16))
        let uuid = UUID(uuid: (bytes[0],bytes[1],bytes[2],bytes[3],bytes[4],bytes[5],bytes[6],bytes[7],bytes[8],bytes[9],bytes[10],bytes[11],bytes[12],bytes[13],bytes[14],bytes[15]))
        return .init(uuid: uuid)
    }
    public func partPlans(mediaID: MediaID, contentType: String, byteCount: Int64, checksum: ResourceChecksum, requestedParts: [Int], expiresAt: Date) async throws -> [ResourceTransferPlan] {
        try await makePartPlans(mediaID:mediaID,contentType:contentType,byteCount:byteCount,checksum:checksum,
            requestedParts:requestedParts,expiresAt:expiresAt,grant:{ _ in nil })
    }
    public func backgroundPlans(mode: ResourceTransferMode, mediaID:MediaID,contentType:String,byteCount:Int64,checksum:ResourceChecksum,
        requestedParts:[Int],sessionID:MediaUploadSessionID,generation:Int64,issuedAt:Date,expiresAt:Date) async throws -> [ResourceTransferPlan] {
        guard mode == .httpPartPut else { throw ResourceProviderError.unsupportedCapability }
        return try await makePartPlans(mediaID:mediaID,contentType:contentType,byteCount:byteCount,checksum:checksum,
            requestedParts:requestedParts,expiresAt:expiresAt,grant:{ number in
                try .init(id:UUID(),sessionID:sessionID,generation:generation,mediaID:mediaID,partNumber:number,issuedAt:issuedAt,expiresAt:expiresAt)
            })
    }
    private func makePartPlans(mediaID:MediaID,contentType:String,byteCount:Int64,checksum:ResourceChecksum,
        requestedParts:[Int],expiresAt:Date,grant:(Int) throws -> ResourceBackgroundAuthorization?) async throws -> [ResourceTransferPlan] {
        let count = try partCount(byteCount)
        guard requestedParts.count <= ResourceUploadTargetsRequest.maximumTargetBatch,
              Set(requestedParts).count == requestedParts.count,
              requestedParts.allSatisfy({ (1...count).contains($0) }) else { throw ResourceProviderError.preconditionFailed }
        var plans: [ResourceTransferPlan] = []
        for number in requestedParts.isEmpty ? Array(1...count) : requestedParts {
            guard try await confirmedPart(mediaID: mediaID, byteCount: byteCount, checksum: checksum, number: number) == nil
            else { continue }
            let start = Int64(number - 1) * Self.partBytes
            let length = min(Self.partBytes,byteCount - start)
            let id = partID(mediaID:mediaID,checksum:checksum,number:number)
            let authorization = try grant(number)
            let target: MediaProviderUploadTarget
            if let authorization { target = try await provider.issueBackgroundUploadTarget(mediaID:id,contentType:contentType,byteCount:length,authorization:authorization) }
            else { target = try await provider.issueUploadTarget(mediaID:id,contentType:contentType,byteCount:length,expiresAt:expiresAt) }
            plans.append(try .init(mode:.httpPartPut,url:target.url,headers:target.headers.map { try .init(name:$0.key,value:$0.value) },expiresAt:expiresAt,expectedByteCount:length,byteRange:.init(lowerBound:start,upperBound:start + length - 1),partNumber:number,backgroundAuthorization:authorization))
            if requestedParts.isEmpty { break }
        }
        return plans
    }

    private func confirmedPart(mediaID: MediaID, byteCount: Int64, checksum: ResourceChecksum,
                               number: Int) async throws -> ResourceUploadPart? {
        try Task.checkCancellation()
        let id = partID(mediaID: mediaID, checksum: checksum, number: number)
        do {
            let target = try await provider.issueDownloadTarget(mediaID: id, expiresAt: Date().addingTimeInterval(60))
            let object = try await provider.downloadedObject(mediaID: id, targetURL: target.url)
            let expected = min(Self.partBytes, byteCount - Int64(number - 1) * Self.partBytes)
            guard object.byteCount == expected else { throw ResourceProviderError.integrityMismatch }
            return try .init(number: number, byteCount: expected, receipt: id.rawValue)
        } catch LocalFilesystemMediaProviderError.objectUnavailable { return nil }
    }

    public func confirmedParts(mediaID: MediaID, byteCount: Int64, checksum: ResourceChecksum) async throws -> [ResourceUploadPart] {
        var parts:[ResourceUploadPart] = []
        for number in 1...(try partCount(byteCount)) {
            if let part = try await confirmedPart(mediaID: mediaID, byteCount: byteCount, checksum: checksum, number: number) {
                parts.append(part)
            }
        }
        return parts
    }
    public func completedParts(mediaID: MediaID, byteCount: Int64, checksum: ResourceChecksum, parts: [ResourceUploadPart]) async throws -> ResourceByteStream {
        let confirmed = try await confirmedParts(mediaID:mediaID,byteCount:byteCount,checksum:checksum)
        guard confirmed.count == (try partCount(byteCount)), parts == confirmed else { throw ResourceProviderError.preconditionFailed }
        var files:[LocalFilesystemDownloadedObject] = []
        for part in confirmed {
            let id = partID(mediaID:mediaID,checksum:checksum,number:part.number)
            let target = try await provider.issueDownloadTarget(mediaID:id,expiresAt:Date().addingTimeInterval(60))
            files.append(try await provider.downloadedObject(mediaID:id,targetURL:target.url))
        }
        let reader = MultipartReader(files:files)
        return ResourceByteStream { try await reader.next() }
    }
    public func abortParts(mediaID: MediaID, byteCount: Int64, checksum: ResourceChecksum) async throws {
        for number in 1...(try partCount(byteCount)) { try await provider.purge(mediaID:partID(mediaID:mediaID,checksum:checksum,number:number)) }
    }
}
private actor MultipartReader {
    private var files: [LocalFilesystemDownloadedObject]
    private var offset: Int64 = 0
    private var reading = false
    init(files: [LocalFilesystemDownloadedObject]) { self.files = files }
    func next() async throws -> Data? {
        try Task.checkCancellation()
        guard !reading else { throw ResourceProviderError.preconditionFailed }
        reading = true
        defer { reading = false }
        do {
            while let file = files.first {
                let data = try await file.readChunk(offset: offset, maximumBytes: 65_536)
                if !data.isEmpty { offset += Int64(data.count); return data }
                files.removeFirst()
                offset = 0
            }
            return nil
        } catch {
            files.removeAll()
            throw error
        }
    }
}
