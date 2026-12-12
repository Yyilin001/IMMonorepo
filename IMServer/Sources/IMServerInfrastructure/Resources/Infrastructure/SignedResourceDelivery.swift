import IMServerContracts
import IMServerApplication
import Crypto
import Foundation
import IMCore
import Synchronization

/// OSS signs an exact immutable key for direct client GET. Local proxy
/// capabilities are authenticated before every cache lookup.
public actor SignedResourceDelivery: ResourceDelivery, ResourceByteServing {
    private let registry:ResourceStorageRegistry
    private let baseURL:URL
    private let keyID:String
    private let keys:[String:Data]
    private let now:@Sendable () -> Date
    private let maximumCacheBytes:Int
    private let maximumObjectBytes:Int64
    private let streamAdmissions = ResourceStreamAdmissions()
    private var cache:[DeliveryCacheKey:Data]=[:]
    private var order:[DeliveryCacheKey]=[]
    private var cacheBytes=0
    private var inFlight:[DeliveryCacheKey:DeliveryFlight]=[:]
    private var originReads=0
    public init(registry:ResourceStorageRegistry,baseURL:URL,keyID:String,keys:[String:Data],maximumCacheBytes:Int=32*1_024*1_024,
                now:@escaping @Sendable () -> Date=Date.init, maximumObjectBytes:Int64=256*1_024*1_024) throws {
        guard baseURL.scheme=="https",baseURL.host != nil,baseURL.query==nil,baseURL.fragment==nil,
              keys[keyID]?.count==32,keys.values.allSatisfy({$0.count==32}),maximumCacheBytes>=512*1_024,
              maximumObjectBytes > 0, maximumObjectBytes <= Int64(Int.max),
              !keyID.isEmpty,keyID.utf8.count<=64,keyID.utf8.allSatisfy({(48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||$0==45})
        else { throw ResourceProviderError.configurationInvalid }
        self.registry=registry;self.baseURL=baseURL;self.keyID=keyID;self.keys=keys;self.maximumCacheBytes=maximumCacheBytes;self.now=now
        self.maximumObjectBytes=maximumObjectBytes
    }
    public func issue(_ request:AuthorizedResourceDelivery) async throws -> ResourceTransferPlan {
        let instant=now()
        guard request.expiresAt>instant,request.expiresAt<=instant.addingTimeInterval(120),request.facts.byteCount<=maximumObjectBytes
        else { throw ResourceProviderError.preconditionFailed }
        let storage = try registry.storage(for:request.facts.reference.binding)
        let checksum = try ResourceChecksum(value: request.facts.sha256.map { String(format: "%02x", $0) }.joined())
        let manifest = request.facts.blockManifest
        let interval = request.range?.byteRange
        let scope: String?
        if let range = request.range {
            guard let manifest, manifest.digest == range.manifestDigest,
                  manifest.containsWholeBlocks(range.byteRange),
                  storage is any RangeDownloadStorage
            else { throw ResourceProviderError.preconditionFailed }
            scope = OSSSigner.hex(Data(SHA256.hash(data: try ServerJSON.encode(range))))
        } else { scope = nil }
        let grant: ResourceBackgroundDownloadAuthorization?
        if request.facts.byteCount <= 512 * 1_024 * 1_024, instant.timeIntervalSince1970 > 0 {
            grant = try .init(id: UUID(), expectedByteCount: request.facts.byteCount,
                checksum: checksum, issuedAt: instant, expiresAt: request.expiresAt, byteRange: interval,
                requestGeneration: request.range?.requestGeneration, manifestDigest: request.range?.manifestDigest)
        } else { grant = nil }
        guard interval == nil || grant != nil else { throw ResourceProviderError.preconditionFailed }
        func plan(url: URL, headers: [ResourceTransferHeader] = []) throws -> ResourceTransferPlan {
            try .init(mode: interval == nil ? .httpGet : .httpRangeGet, url: url, headers: headers,
                expiresAt: request.expiresAt, expectedByteCount: interval?.byteCount ?? request.facts.byteCount,
                byteRange: interval, checksum: checksum, backgroundDownloadAuthorization: grant, blockManifest: manifest)
        }
        if let oss = storage as? OSSObjectStorage {
            var signed: [String: String] = [:]
            var headers: [ResourceTransferHeader] = []
            if let interval, let scope {
                // OSS signs the exact Range header. The client sets it from byteRange.
                signed["range"] = "bytes=\(interval.lowerBound)-\(interval.upperBound)"
                signed["x-resource-range-scope"] = scope
                headers = [try .init(name: "x-resource-range-scope", value: scope)]
            }
            let url = try await oss.client.signer().presignedURL(endpoint: oss.client.configuration.clientEndpoint,
                method: "GET", key: oss.key(request.facts.reference), headers: signed, additionalHeaders: Set(signed.keys),
                now: instant, expiresAt: request.expiresAt)
            return try plan(url: url, headers: headers)
        }
        let claims=DeliveryClaims(reference:request.facts.reference,byteCount:request.facts.byteCount,
            sha256:request.facts.sha256,expiresAt:request.expiresAt.timeIntervalSince1970,audience:"resource-bytes-v1",method:"GET",
            backgroundDownloadAuthorization: grant, rangeScope: scope)
        guard let signingKey = keys[keyID] else { throw ResourceProviderError.configurationInvalid }
        let encrypted=try AES.GCM.seal(ServerJSON.encode(claims),using:SymmetricKey(data:signingKey))
        guard let combined=encrypted.combined else { throw ResourceProviderError.configurationInvalid }
        let token=keyID+"."+combined.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        guard var url=URLComponents(url:baseURL.appendingPathComponent("api/resource-bytes").appendingPathComponent(request.facts.reference.placementID.uuidString.lowercased()),resolvingAgainstBaseURL:false)
        else { throw ResourceProviderError.configurationInvalid }
        url.queryItems=[.init(name:"cap",value:token)]
        guard let resolvedURL=url.url else { throw ResourceProviderError.configurationInvalid }
        return try plan(url: resolvedURL)
    }
    public func bytes(placementID:UUID,capability:String) async throws -> Data {
        let claims=try verify(placementID:placementID,capability:capability)
        guard claims.backgroundDownloadAuthorization?.byteRange == nil else { throw ResourceProviderError.notFound }
        return try await cachedBytes(placementID: placementID, capability: capability, claims: claims)
    }

    private func cachedBytes(placementID: UUID, capability: String, claims: DeliveryClaims) async throws -> Data {
        guard claims.byteCount <= 512*1_024 else { throw ResourceProviderError.unsupportedCapability }
        let cacheKey = DeliveryCacheKey(reference:claims.reference,byteCount:claims.byteCount,sha256:claims.sha256)
        if let cached=cache[cacheKey] { return cached }
        let flight:DeliveryFlight
        if let existing=inFlight[cacheKey] { flight=existing }
        else {
            guard inFlight.count<64 else { throw ResourceProviderError.throttled(retryAfter:1) }
            let storage=try registry.storage(for:claims.reference.binding)
            originReads += 1
            let task=Task {
                let facts=try await storage.inspect(claims.reference)
                guard facts.byteCount==claims.byteCount,facts.sha256==claims.sha256 else { throw ResourceProviderError.integrityMismatch }
                let stream=try await storage.read(claims.reference)
                var data=Data()
                while let chunk=try await stream.next() {
                    guard chunk.count<=512*1_024-data.count else { throw ResourceProviderError.integrityMismatch }
                    data.append(chunk)
                }
                guard Int64(data.count)==claims.byteCount,Data(SHA256.hash(data:data))==claims.sha256 else { throw ResourceProviderError.integrityMismatch }
                return data
            }
            flight = .init(id:UUID(),task:task)
            inFlight[cacheKey]=flight
        }
        do {
            let data=try await flight.task.value
            if inFlight[cacheKey]?.id == flight.id { inFlight[cacheKey]=nil }
            _ = try verify(placementID:placementID,capability:capability)
            if cache[cacheKey]==nil {
                while (cacheBytes+data.count>maximumCacheBytes || cache.count>=512),!order.isEmpty {
                    let old=order.removeFirst();cacheBytes -= cache.removeValue(forKey:old)?.count ?? 0
                }
                cache[cacheKey]=data;order.append(cacheKey);cacheBytes += data.count
            }
            return data
        } catch {
            // A late waiter for a failed task must not remove the next recovery attempt.
            if inFlight[cacheKey]?.id == flight.id { inFlight[cacheKey]=nil }
            throw error
        }
    }
    public func stream(placementID: UUID, capability: String,
                       select: @Sendable (Int64, String) -> ResourceResponseRange) async throws -> ResourceByteResponse {
        let claims = try verify(placementID: placementID, capability: capability)
        let etag = "\"" + claims.sha256.map { String(format: "%02x", $0) }.joined() + "\""
        let storage = try registry.storage(for: claims.reference.binding)
        let full = 0..<claims.byteCount
        var selection = select(claims.byteCount, etag)
        if let allowed = claims.backgroundDownloadAuthorization?.byteRange {
            guard selection == .selected(allowed.lowerBound, allowed.upperBound + 1),
                  storage is any RangeReadableStorage
            else { throw ResourceProviderError.notFound }
        }
        let interval: Range<Int64>
        switch selection {
        case .unsatisfiable:
            interval = 0..<0
        case .full:
            interval = full
        case .selected(let lower, let upper):
            guard lower >= 0, lower < upper, upper <= claims.byteCount else { throw ResourceProviderError.preconditionFailed }
            // Sequential-only providers return one 200 response instead of reading
            // and discarding the entire object for each partial request.
            if claims.byteCount > 512 * 1_024, !(storage is any RangeReadableStorage) {
                selection = .full
                interval = full
            } else {
                interval = lower..<upper
            }
        }
        if claims.byteCount <= 512 * 1_024 {
            let cached = try await cachedBytes(placementID: placementID, capability: capability, claims: claims)
            let part = interval == full ? cached : cached.subdata(in: Int(interval.lowerBound)..<Int(interval.upperBound))
            let reader = CachedResourceReader(part, expiresAt: claims.expiresAt, now: now)
            return .init(byteCount: claims.byteCount, etag: etag, range: selection,
                         bytes: .init { try await reader.next() }, close: { await reader.close() })
        }
        let permit = try streamAdmissions.acquire()
        do {
            let facts = try StoredObjectFacts(reference: claims.reference, byteCount: claims.byteCount, sha256: claims.sha256)
            let input: ResourceByteStream
            if let storage = storage as? any RangeReadableStorage {
                input = try await storage.read(facts, range: interval)
            } else {
                guard try await storage.inspect(claims.reference) == facts else { throw ResourceProviderError.integrityMismatch }
                input = interval.isEmpty ? .init { nil } : try await storage.read(claims.reference)
            }
            _ = try verify(placementID: placementID, capability: capability)
            let reader = VerifiedResourceReader(input: input, claims: claims, interval: interval, permit: permit, now: now)
            return .init(byteCount: claims.byteCount, etag: etag, range: selection,
                         bytes: .init { try await reader.next() }, close: { await reader.close() })
        } catch { permit.release(); throw error }
    }
    package func originReadCount() -> Int { originReads }
    private func verify(placementID:UUID,capability:String) throws -> DeliveryClaims {
        guard capability.utf8.count<=8192 else { throw ResourceProviderError.notFound }
        let parts=capability.split(separator:".",maxSplits:1)
        guard parts.count==2,let key=keys[String(parts[0])] else { throw ResourceProviderError.notFound }
        var encoded=String(parts[1]).replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        encoded += String(repeating:"=",count:(4-encoded.count%4)%4)
        guard let encrypted=Data(base64Encoded:encoded),
              let box=try? AES.GCM.SealedBox(combined:encrypted),
              let plaintext=try? AES.GCM.open(box,using:SymmetricKey(data:key)),
              let claims=try? ServerJSON.decode(DeliveryClaims.self,from:plaintext),
              claims.reference.placementID==placementID,claims.audience=="resource-bytes-v1",claims.method=="GET",
              claims.expiresAt>now().timeIntervalSince1970,claims.sha256.count==32,claims.byteCount>0,claims.byteCount<=maximumObjectBytes
        else { throw ResourceProviderError.notFound }
        if let grant = claims.backgroundDownloadAuthorization {
            guard (grant.byteRange == nil) == (claims.rangeScope == nil),
                  grant.expectedByteCount == claims.byteCount,
                  grant.checksum.value == claims.sha256.map({ String(format: "%02x", $0) }).joined(),
                  Int64(exactly: (claims.expiresAt * 1_000).rounded(.down)) == grant.expiresAtMilliseconds
            else { throw ResourceProviderError.notFound }
        }
        return claims
    }
}
private struct DeliveryCacheKey:Hashable,Sendable {
    let reference:StoredObjectReference
    let byteCount:Int64
    let sha256:Data
}
private struct DeliveryFlight:Sendable {
    let id:UUID
    let task:Task<Data,any Error>
}
private struct DeliveryClaims:Codable,Sendable {
    let reference:StoredObjectReference;let byteCount:Int64;let sha256:Data
    let expiresAt:TimeInterval;let audience:String;let method:String
    let backgroundDownloadAuthorization: ResourceBackgroundDownloadAuthorization?
    let rangeScope: String?
}

private actor CachedResourceReader {
    let data:Data
    let expiresAt:TimeInterval
    let now:@Sendable () -> Date
    var offset=0
    init(_ data:Data,expiresAt:TimeInterval,now:@escaping @Sendable () -> Date) {
        self.data=data;self.expiresAt=expiresAt;self.now=now
    }
    func close() { offset=data.count }
    func next() throws -> Data? {
        try Task.checkCancellation()
        guard expiresAt>now().timeIntervalSince1970 else { throw ResourceProviderError.notFound }
        guard offset < data.count else { return nil }
        let end=min(offset+65_536,data.count)
        defer { offset=end }
        return data.subdata(in:offset..<end)
    }
}

private final class ResourceStreamPermit:Sendable {
    private let admissions:ResourceStreamAdmissions
    private let active=Mutex(true)
    init(admissions:ResourceStreamAdmissions) { self.admissions=admissions }
    func release() {
        let owned=active.withLock { active in let previous=active; active=false; return previous }
        if owned { admissions.release() }
    }
    deinit { release() }
}

private final class ResourceStreamAdmissions:Sendable {
    private let count=Mutex(0)
    func acquire() throws -> ResourceStreamPermit {
        try count.withLock { value in
            guard value < 16 else { throw ResourceProviderError.throttled(retryAfter:1) }
            value += 1
        }
        return .init(admissions:self)
    }
    func release() { count.withLock { $0 -= 1 } }
}

private actor VerifiedResourceReader {
    let input:ResourceByteStream
    let claims:DeliveryClaims
    let permit:ResourceStreamPermit
    let now:@Sendable () -> Date
    var count:Int64=0
    let expectedCount: Int64
    var digest: SHA256?
    var finished=false
    var reading=false
    var closeWaiters:[CheckedContinuation<Void,Never>]=[]
    init(input:ResourceByteStream,claims:DeliveryClaims,interval:Range<Int64>,permit:ResourceStreamPermit,now:@escaping @Sendable () -> Date) {
        expectedCount = interval.upperBound - interval.lowerBound
        digest = expectedCount == claims.byteCount ? SHA256() : nil
        self.input=input;self.claims=claims;self.permit=permit;self.now=now
    }
    /// Close waits for an outstanding storage read instead of releasing its slot early.
    func close() async {
        finished=true
        if reading {
            await withCheckedContinuation { closeWaiters.append($0) }
        } else { permit.release() }
    }
    func next() async throws -> Data? {
        guard !finished else { return nil }
        guard !reading else { throw ResourceProviderError.preconditionFailed }
        reading=true
        defer {
            reading=false
            if finished {
                permit.release()
                let waiters=closeWaiters;closeWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            }
        }
        do {
            try Task.checkCancellation()
            guard claims.expiresAt > now().timeIntervalSince1970 else { throw ResourceProviderError.notFound }
            let next=try await input.next()
            guard !finished else { throw CancellationError() }
            try Task.checkCancellation()
            guard claims.expiresAt > now().timeIntervalSince1970 else { throw ResourceProviderError.notFound }
            guard let chunk=next else {
                guard count == expectedCount else { throw ResourceProviderError.integrityMismatch }
                if let digest, Data(digest.finalize()) != claims.sha256 { throw ResourceProviderError.integrityMismatch }
                finished=true;permit.release();return nil
            }
            guard !chunk.isEmpty, Int64(chunk.count)<=expectedCount-count else { throw ResourceProviderError.integrityMismatch }
            count += Int64(chunk.count);digest?.update(data:chunk)
            return chunk
        } catch { finished=true;permit.release();throw error }
    }
}
