import IMCore
@testable import IMServerApplication
import Crypto
import Foundation
import Synchronization
import IMServerHTTP
import Vapor
import VaporTesting
import HTTPTypes
import Testing
@testable import IMServerInfrastructure

struct ResourceDeliveryContractTests {
    @Test func signedBackgroundIntervalDoesNotGrantTheWholeObject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try LocalResourceStorage(root: root, binding: .init(id: "range", configurationRevision: 1))
        let reference = try storage.allocate()
        let bytes = Data(repeating: 2, count: 1_048_576) + Data("tail".utf8)
        let source = DeliveryTestChunks(bytes)
        let facts = try await storage.write(reference, byteCount: Int64(bytes.count), sha256: Data(SHA256.hash(data: bytes)),
            bytes: .init { await source.next() })
        let manifest = try #require(facts.blockManifest)
        #expect(manifest.blockChecksums.count == 2)
        let registry = try ResourceStorageRegistry(storages: [storage], defaultBinding: storage.binding)
        let delivery = try SignedResourceDelivery(registry: registry, baseURL: URL(string: "https://resources.example")!,
            keyID: "test", keys: ["test": Data(repeating: 3, count: 32)])
        let range = try ResourceReadRange(byteRange: .init(lowerBound: 1_048_576, upperBound: 1_048_579),
            requestGeneration: UUID(), manifestDigest: manifest.digest, actor: .init(uuid: UUID()),
            device: .init(uuid: UUID()), media: .init(uuid: UUID()), message: nil)
        let plan = try await delivery.issue(.init(facts: facts, expiresAt: Date().addingTimeInterval(30), range: range))
        #expect(range.matches(plan) && plan.expectedByteCount == 4)
        let token = try #require(URLComponents(url: plan.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        await #expect(throws: ResourceProviderError.notFound) {
            _ = try await delivery.stream(placementID: reference.placementID, capability: token)
        }
        await #expect(throws: ResourceProviderError.notFound) {
            _ = try await delivery.stream(placementID: reference.placementID, capability: token) { _, _ in .selected(0, 4) }
        }
        let response = try await delivery.stream(placementID: reference.placementID, capability: token) { _, _ in
            .selected(1_048_576, 1_048_580)
        }
        #expect(try await response.bytes.next() == Data("tail".utf8))
        #expect(try await response.bytes.next() == nil)
        await response.close()
    }

    @Test func foregroundRangesReadEachOriginByteOnlyOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try LocalResourceStorage(root: root, binding: .init(id: "seekable", configurationRevision: 1))
        let reference = try local.allocate()
        let block = 1_048_576
        var data = Data()
        for i in 0..<128 { data.append(Data(repeating: UInt8(i), count: 65_536)) }
        let source = DeliveryTestChunks(data)
        let facts = try await local.write(reference, byteCount: Int64(data.count), sha256: Data(SHA256.hash(data: data)),
            bytes: .init { await source.next() })
        let storage = CountingRangeStorage(local)
        let registry = try ResourceStorageRegistry(storages: [storage], defaultBinding: local.binding)
        let delivery = try SignedResourceDelivery(registry: registry, baseURL: URL(string: "https://resources.example")!,
            keyID: "test", keys: ["test": Data(repeating: 3, count: 32)])
        let plan = try await delivery.issue(.init(facts: facts, expiresAt: Date().addingTimeInterval(60)))
        let path = URI(string: plan.url.path + "?" + (plan.url.query ?? ""))
        let app = try Application(.testing)
        VaporResourceByteRoutes(delivery: delivery).register(on: app)
        let expected = data
        do {
            try await app.testing(.inMemory) { client in
                var tag: String?
                for index in 0..<8 {
                    let offset = index * block
                    var headers: HTTPFields = [.range: "bytes=\(offset)-\(offset + block - 1)"]
                    headers[.ifRange] = tag
                    let reply = try await client.send(.get, headers: headers, to: path)
                    #expect(reply.status == .partialContent)
                    let received = try await reply.body.data()
                    #expect(received == expected.subdata(in: offset..<(offset + block)))
                    tag = try #require(reply.headers[.eTag])
                }
                #expect(storage.readBytes == expected.count)
                let invalid = try await client.send(.get, headers: [.range: "bytes=\(expected.count)-"], to: path)
                #expect(invalid.status == .rangeNotSatisfiable)
                #expect(storage.readBytes == expected.count)
                let stale = try await client.send(.get, headers: [.range: "bytes=100-101", .ifRange: "\"stale\""], to: path)
                #expect(stale.status == .ok)
                let full = try await stale.body.data()
                #expect(full == expected)
            }
            try await app.shutdown()
        } catch { try? await app.shutdown(); throw error }
    }

    @Test func authorizedDownloadDelegationBindsTheSignedCapabilityToExactBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try LocalResourceStorage(root: root, binding: .init(id: "background-download", configurationRevision: 1))
        let reference = try storage.allocate(), bytes = Data("download".utf8)
        let source = DeliveryTestChunks(bytes)
        let facts = try await storage.write(reference, byteCount: Int64(bytes.count), sha256: Data(SHA256.hash(data: bytes)),
            bytes: .init { await source.next() })
        let registry = try ResourceStorageRegistry(storages: [storage], defaultBinding: storage.binding)
        let delivery = try SignedResourceDelivery(registry: registry, baseURL: URL(string: "https://resources.example")!,
            keyID: "test", keys: ["test": Data(repeating: 3, count: 32)])
        let plan = try await delivery.issue(.init(facts: facts, expiresAt: Date().addingTimeInterval(30)))
        let grant = try #require(plan.backgroundDownloadAuthorization)
        #expect(grant.checksum == plan.checksum && grant.expectedByteCount == Int64(bytes.count))
        #expect(grant.expiresAtMilliseconds == plan.expiresAtUnixMilliseconds)
        let token = try #require(URLComponents(url: plan.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        #expect(try await delivery.bytes(placementID: reference.placementID, capability: token) == bytes)
        await #expect(throws: ResourceProviderError.notFound) {
            _ = try await delivery.bytes(placementID: UUID(), capability: token)
        }
    }
    @Test func aSlowOriginCannotReleaseBytesAfterCapabilityExpiry() async throws {
        let clock=DeliveryTestClock(Date())
        let binding=try StorageBinding(id:"slow-origin",configurationRevision:1)
        let reference=try StoredObjectReference(placementID:UUID(),binding:binding,handle:Data([1]))
        let facts=try StoredObjectFacts(reference:reference,byteCount:700_000,sha256:Data(repeating:0,count:32))
        let storage=ExpiryDuringReadStorage(facts:facts,clock:clock)
        let registry=try ResourceStorageRegistry(storages:[storage],defaultBinding:binding)
        let delivery=try SignedResourceDelivery(registry:registry,baseURL:URL(string:"https://resources.example")!,keyID:"test",keys:["test":Data(repeating:3,count:32)],now:{clock.get()})
        let plan=try await delivery.issue(.init(facts:facts,expiresAt:clock.get().addingTimeInterval(5)))
        let token=try #require(URLComponents(url:plan.url,resolvingAgainstBaseURL:false)?.queryItems?.first?.value)
        let opened=try await delivery.stream(placementID:reference.placementID,capability:token)
        await #expect(throws:ResourceProviderError.notFound) { _ = try await opened.bytes.next() }
    }
    @Test func sharedCacheRequiresExactBindingAndVerifiedFacts() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let a=try LocalResourceStorage(root:root.appendingPathComponent("a"),binding:.init(id:"a",configurationRevision:1))
        let b=try LocalResourceStorage(root:root.appendingPathComponent("b"),binding:.init(id:"b",configurationRevision:2))
        let id=UUID()
        let first=try a.allocate(placementID:id), second=try b.allocate(placementID:id)
        let bytesA=Data([1,2,3]), bytesB=Data([4,5,6])
        let sourceA=DeliveryTestChunks(bytesA), sourceB=DeliveryTestChunks(bytesB)
        let factsA=try await a.write(first,byteCount:3,sha256:Data(SHA256.hash(data:bytesA)),bytes:.init { await sourceA.next() })
        let factsB=try await b.write(second,byteCount:3,sha256:Data(SHA256.hash(data:bytesB)),bytes:.init { await sourceB.next() })
        let registry=try ResourceStorageRegistry(storages:[a,b],defaultBinding:b.binding)
        let delivery=try SignedResourceDelivery(registry:registry,baseURL:URL(string:"https://resources.example")!,keyID:"test",keys:["test":Data(repeating:3,count:32)])
        func token(_ facts:StoredObjectFacts) async throws -> String {
            let plan=try await delivery.issue(.init(facts:facts,expiresAt:Date().addingTimeInterval(30)))
            return try #require(URLComponents(url:plan.url,resolvingAgainstBaseURL:false)?.queryItems?.first?.value)
        }
        #expect(try await delivery.bytes(placementID:id,capability:token(factsA))==bytesA)
        #expect(try await delivery.bytes(placementID:id,capability:token(factsB))==bytesB)
        let conflictingFacts=try StoredObjectFacts(reference:first,byteCount:3,sha256:factsB.sha256)
        let conflictingToken=try await token(conflictingFacts)
        await #expect(throws:ResourceProviderError.integrityMismatch) {
            _ = try await delivery.bytes(placementID:id,capability:conflictingToken)
        }
        #expect(await delivery.originReadCount()==3)
    }
    @Test func largeAttachmentsStreamUnderAdmissionAndExpiryLimits() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let storage=try LocalResourceStorage(root:root,binding:.init(id:"stream",configurationRevision:1))
        let reference=try storage.allocate()
        let payload=Data(repeating:9,count:700_000)
        let source=DeliveryTestChunks(payload)
        let facts=try await storage.write(reference,byteCount:Int64(payload.count),sha256:Data(SHA256.hash(data:payload)),bytes:.init { await source.next() })
        let registry=try ResourceStorageRegistry(storages:[storage],defaultBinding:storage.binding)
        let clock=DeliveryTestClock(Date())
        let delivery=try SignedResourceDelivery(registry:registry,baseURL:URL(string:"https://resources.example")!,keyID:"test",keys:["test":Data(repeating:3,count:32)],now:{clock.get()})
        let plan=try await delivery.issue(.init(facts:facts,expiresAt:clock.get().addingTimeInterval(30)))
        let token=try #require(URLComponents(url:plan.url,resolvingAgainstBaseURL:false)?.queryItems?.first?.value)
        await #expect(throws:ResourceProviderError.unsupportedCapability) { _ = try await delivery.bytes(placementID:reference.placementID,capability:token) }
        var readers:[ResourceByteStream]=[]
        for _ in 0..<16 { readers.append(try await delivery.stream(placementID:reference.placementID,capability:token).bytes) }
        await #expect(throws:ResourceProviderError.throttled(retryAfter:1)) { _ = try await delivery.stream(placementID:reference.placementID,capability:token) }
        var received=Data()
        while let chunk=try await readers[0].next() { #expect(chunk.count<=65_536);received.append(chunk) }
        #expect(received==payload)
        let replacement=try await delivery.stream(placementID:reference.placementID,capability:token)
        #expect(replacement.byteCount==Int64(payload.count))
        clock.advance(31)
        await #expect(throws:ResourceProviderError.notFound) { _ = try await replacement.bytes.next() }
        await #expect(throws:ResourceProviderError.notFound) { _ = try await delivery.stream(placementID:reference.placementID,capability:token) }
        #expect(await delivery.originReadCount()==0)
    }
    @Test func warmCacheStillRequiresValidCapabilityAndColdMissesCoalesce() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let binding=try StorageBinding(id:"a",configurationRevision:1)
        let storage=try LocalResourceStorage(root:root,binding:binding)
        let reference=try storage.allocate()
        let bytes=Data(repeating:1,count:40_000)
        let source=DeliveryTestChunks(bytes)
        let facts=try await storage.write(reference,byteCount:Int64(bytes.count),sha256:Data(SHA256.hash(data:bytes)),bytes:.init { await source.next() })
        let registry=try ResourceStorageRegistry(storages:[storage],defaultBinding:binding)
        let clock=DeliveryTestClock(Date())
        let delivery=try SignedResourceDelivery(registry:registry,baseURL:URL(string:"https://resources.example")!,keyID:"test",keys:["test":Data(repeating:3,count:32)],now:{clock.get()})
        let plan=try await delivery.issue(.init(facts:facts,expiresAt:clock.get().addingTimeInterval(30)))
        let token=try #require(URLComponents(url:plan.url,resolvingAgainstBaseURL:false)?.queryItems?.first?.value)
        try await withThrowingTaskGroup(of:Void.self) { group in
            for _ in 0..<100 { group.addTask { () async throws -> Void in
                let value=try await delivery.bytes(placementID:reference.placementID,capability:token)
                #expect(value==bytes)
            } }
            try await group.waitForAll()
        }
        #expect(await delivery.originReadCount()==1)
        await #expect(throws:ResourceProviderError.notFound) { _ = try await delivery.bytes(placementID:reference.placementID,capability:token+"tamper") }
        await #expect(throws:ResourceProviderError.notFound) { _ = try await delivery.bytes(placementID:UUID(),capability:token) }
        let openCachedStream=try await delivery.stream(placementID:reference.placementID,capability:token)
        clock.advance(31)
        await #expect(throws:ResourceProviderError.notFound) { _ = try await openCachedStream.bytes.next() }
        await #expect(throws:ResourceProviderError.notFound) { _ = try await delivery.bytes(placementID:reference.placementID,capability:token) }
        #expect(await delivery.originReadCount()==1)
    }
}
private struct ExpiryDuringReadStorage:ObjectStorage {
    let facts:StoredObjectFacts
    let clock:DeliveryTestClock
    var binding:StorageBinding { facts.reference.binding }
    func inspect(_ reference:StoredObjectReference) async throws -> StoredObjectFacts { facts }
    func read(_ reference:StoredObjectReference) async throws -> ResourceByteStream {
        .init { clock.advance(10);return Data([1]) }
    }
    func write(_ reference:StoredObjectReference,byteCount:Int64,sha256:Data,bytes:ResourceByteStream) async throws -> StoredObjectFacts { throw ResourceProviderError.unsupportedCapability }
    func delete(_ reference:StoredObjectReference) async throws { throw ResourceProviderError.unsupportedCapability }
}
private actor DeliveryTestChunks {
    let data:Data
    var offset=0
    init(_ data:Data) {self.data=data}
    func next() -> Data? {
        guard offset<data.count else {return nil}
        let end=min(offset+65_536,data.count)
        defer {offset=end}
        return data.subdata(in:offset..<end)
    }
}
private final class DeliveryTestClock:Sendable {
    let value:Mutex<Date>
    init(_ date:Date) {value=Mutex(date)}
    func get() -> Date {value.withLock {$0}}
    func advance(_ seconds:TimeInterval) {value.withLock {$0=$0.addingTimeInterval(seconds)}}
}

private final class CountingRangeStorage: RangeReadableStorage {
    let local: LocalResourceStorage
    let total = Mutex(0)
    var readBytes: Int { total.withLock { $0 } }
    var binding: StorageBinding { local.binding }
    init(_ local: LocalResourceStorage) { self.local = local }
    func read(_ facts: StoredObjectFacts, range: Range<Int64>) async throws -> ResourceByteStream {
        let input = try await local.read(facts, range: range)
        return .init { [self] in
            let chunk = try await input.next()
            total.withLock { $0 += chunk?.count ?? 0 }
            return chunk
        }
    }
    func inspect(_ reference: StoredObjectReference) async throws -> StoredObjectFacts { throw ResourceProviderError.unsupportedCapability }
    func read(_ reference: StoredObjectReference) async throws -> ResourceByteStream { throw ResourceProviderError.unsupportedCapability }
    func write(_ reference: StoredObjectReference, byteCount: Int64, sha256: Data, bytes: ResourceByteStream) async throws -> StoredObjectFacts { throw ResourceProviderError.unsupportedCapability }
    func delete(_ reference: StoredObjectReference) async throws { throw ResourceProviderError.unsupportedCapability }
}
