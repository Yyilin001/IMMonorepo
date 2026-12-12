import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
import IMCore
import Testing
import Synchronization
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

struct RangeDownloadTests {
    @Test func responseProgressMeasuresEachAcceptedRangeAndFullResponseRebuildSeparately() async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
        let hub = ResourceTransferProgressHub(), id = UUID()
        let capture = RangeProgressCapture(hub: hub, id: id)
        let transport = CapturedRangeTransport(base: RangeFixture(body: body), capture: capture)
        try await ResourceDownloadProgressScope.$context.withValue(.init(job: id, hub: hub)) {
            try await URLSessionMediaByteTransfer(transport: transport, chunkBytes: 4).download(target: target(body), destinationURL: destination)
        }
        #expect(capture.headers.compactMap { $0?.expectedBytes } == [4,4,2])
        #expect(capture.bodies.compactMap { $0?.transferredBytes } == [4,4,2])
        #expect(Set(capture.headers.compactMap { $0?.attemptID }).count == 3)
        #expect(hub.snapshot().isEmpty)
        #expect(try Data(contentsOf: destination) == body)
        hub.close()
    }

    @Test func interruptedResponseEndsItsProgressAnd200RebuildDoesNotAddOldPrefix() async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
        let hub = ResourceTransferProgressHub(), id = UUID()
        let initial = RangeProgressCapture(hub: hub, id: id)
        await #expect(throws: URLError.self) {
            try await ResourceDownloadProgressScope.$context.withValue(.init(job: id, hub: hub)) {
                try await URLSessionMediaByteTransfer(transport: CapturedRangeTransport(base: RangeFixture(body: body, failAfterBytes: 2), capture: initial), chunkBytes: 4)
                    .download(target: target(body), destinationURL: destination)
            }
        }
        #expect(initial.bodies.compactMap { $0?.transferredBytes } == [2])
        #expect(hub.snapshot().isEmpty)
        let resumed = RangeProgressCapture(hub: hub, id: id)
        try await ResourceDownloadProgressScope.$context.withValue(.init(job: id, hub: hub)) {
            try await URLSessionMediaByteTransfer(transport: CapturedRangeTransport(base: RangeFixture(body: body, fullResponse: true), capture: resumed), chunkBytes: 4)
                .download(target: target(body), destinationURL: destination)
        }
        #expect(resumed.headers.compactMap { $0?.expectedBytes } == [10])
        #expect(resumed.bodies.compactMap { $0?.transferredBytes } == [10])
        #expect(initial.headers.compactMap { $0 }.first?.attemptID != resumed.headers.compactMap { $0 }.first?.attemptID)
        #expect(hub.snapshot().isEmpty)
        hub.close()
    }

    @Test func rejectedVersionNeverStartsAResponseProgressAttempt() async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
        await #expect(throws: URLError.self) {
            try await URLSessionMediaByteTransfer(transport: RangeFixture(body: body, failAfterBytes: 2), chunkBytes: 4).download(target: target(body), destinationURL: destination)
        }
        let hub = ResourceTransferProgressHub(), id = UUID()
        let capture = RangeProgressCapture(hub: hub, id: id)
        await #expect(throws: RangeDownloadError.versionChanged) {
            try await ResourceDownloadProgressScope.$context.withValue(.init(job: id, hub: hub)) {
                try await URLSessionMediaByteTransfer(transport: CapturedRangeTransport(base: RangeFixture(body: body, etag: "\"other-version\""), capture: capture), chunkBytes: 4)
                    .download(target: target(body), destinationURL: destination)
            }
        }
        #expect(capture.headers.isEmpty && capture.bodies.isEmpty && hub.snapshot().isEmpty)
        hub.close()
    }
    @Test func everyRangeRequestRetainsNetworkRestrictionsAndCannotRelaxAnExistingRestriction() async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
        let expected = ResourceDownloadNetworkConstraints(allowsCellular: false, allowsExpensive: false, allowsConstrained: false)
        let restricted = try target(body).restrictingNetwork(to: expected).restrictingNetwork(to: .unrestricted)
        let transport = RangeFixture(body: body)
        #expect(restricted.networkConstraints == expected)
        #if canImport(Darwin)
        try await URLSessionMediaByteTransfer(transport: transport, chunkBytes: 4).download(target: restricted, destinationURL: destination)
        let requests = await transport.recorded
        #expect(requests.count == 3)
        for request in requests {
            #expect(!request.allowsCellularAccess)
            #expect(!request.allowsExpensiveNetworkAccess)
            #expect(!request.allowsConstrainedNetworkAccess)
        }
        #expect(try Data(contentsOf: destination) == body)
        #else
        await #expect(throws: NetworkPolicyError.unsupportedConstraints) {
            try await URLSessionMediaByteTransfer(transport: transport, chunkBytes: 4)
                .download(target: restricted, destinationURL: destination)
        }
        #expect(await transport.recorded.isEmpty)
        #endif
    }
    @Test(arguments: ["rebuild", "rebuild-corrupt", "rebuild-changed"])
    func verifiedPrefixRequiresSameEntityAndFinalChecksum(path: String) async throws {
        let body = Data("abcdefghij".utf8), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("download")
        let plan = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpGet,
            url: URL(string: "https://provider.invalid/" + path)!, expiresAt: .now.addingTimeInterval(60),
            expectedByteCount: 10, checksum: .init(value: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined())))
        await #expect(throws: URLError.self) {
            try await URLSessionMediaByteTransfer(transport: RangeFixture(body: body, failAfterBytes: 2), chunkBytes: 4)
                .download(target: plan, destinationURL: destination)
        }
        let diagnostics = NetworkDiagnostics()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeRangeProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let downloader = URLSessionMediaByteTransfer(session: session, diagnostics: diagnostics)
        if path == "rebuild-corrupt" {
            await #expect(throws: ClientMediaTransferError.checksumMismatch) { try await downloader.download(target: plan, destinationURL: destination) }
        } else { try await downloader.download(target: plan, destinationURL: destination) }
        let metrics = diagnostics.snapshot().resources
        #expect(metrics.count == 1)
        let metric = try #require(metrics.first)
        #expect(metric.bodyBytesReceived == 10)
        #expect(metric.verifiedRangeRebuildPrefixBytes == (path == "rebuild" ? 2 : nil))
        #expect(FileManager.default.fileExists(atPath: destination.path) == (path != "rebuild-corrupt"))
    }


    private let body = Data("abcdefghij".utf8)
    private func target(_ bytes: Data) throws -> ClientMediaTransferTarget {
        try .init(downloadPlan: .init(mode: .httpGet,url: URL(string:"https://provider.invalid/object?signature=secret")!,expiresAt: Date().addingTimeInterval(60),expectedByteCount: Int64(bytes.count),checksum: .init(value: SHA256.hash(data: bytes).map { String(format:"%02x",$0) }.joined())))
    }
    private func destination() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "range-\(UUID())")
        try FileManager.default.createDirectory(at: root,withIntermediateDirectories: true)
        return root.appending(path:"download")
    }
    @Test func interruptedRangeResumesSameVersionAndNeverPersistsSignature() async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
        let first = RangeFixture(body: body,failAfterBytes: 2)
        let target = try target(body)
        await #expect(throws: URLError.self) { try await URLSessionMediaByteTransfer(transport:first,chunkBytes:4).download(target:target,destinationURL:destination) }
        let journal = try String(contentsOf:destination.appendingPathExtension("range-journal"),encoding:.utf8)
        #expect(!journal.contains("signature") && !journal.contains("secret") && !journal.contains("https"))
        let resumed = RangeFixture(body:body)
        try await URLSessionMediaByteTransfer(transport:resumed,chunkBytes:4).download(target:target,destinationURL:destination)
        #expect(try Data(contentsOf:destination) == body)
        #expect(await resumed.ranges().first == "bytes=2-5")
        #expect(await resumed.ifRanges().first == "\"version-1\"")
        #expect(!FileManager.default.fileExists(atPath:destination.appendingPathExtension("range-journal").path))
    }
    @Test func provider200RestartsRatherThanAppending() async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at:destination.deletingLastPathComponent()) }
        let target = try target(body)
        await #expect(throws: URLError.self) { try await URLSessionMediaByteTransfer(transport:RangeFixture(body:body,failAfterBytes:2),chunkBytes:4).download(target:target,destinationURL:destination) }
        let fallback = RangeFixture(body:body,fullResponse:true)
        try await URLSessionMediaByteTransfer(transport:fallback,chunkBytes:4).download(target:target,destinationURL:destination)
        #expect(try Data(contentsOf:destination) == body)
        #expect(await fallback.ranges().first == "bytes=2-5")
    }
    @Test func changedETagCannotMixVersions() async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at:destination.deletingLastPathComponent()) }
        let target = try target(body)
        await #expect(throws: URLError.self) { try await URLSessionMediaByteTransfer(transport:RangeFixture(body:body,failAfterBytes:2),chunkBytes:4).download(target:target,destinationURL:destination) }
        await #expect(throws: RangeDownloadError.versionChanged) {
            try await URLSessionMediaByteTransfer(transport:RangeFixture(body:body,etag:"\"version-2\""),chunkBytes:4).download(target:target,destinationURL:destination)
        }
        #expect(!FileManager.default.fileExists(atPath:destination.path))
        let bytes = try Data(contentsOf:destination.appendingPathExtension("range-journal"))
        #expect(try JSONDecoder().decode(RangeDownloadJournal.self,from:bytes).offset == 0)
    }
    @Test(arguments: [false,true]) func uncommittedTailAndTamperedPrefixAreNotResumeInputs(tampered: Bool) async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at:destination.deletingLastPathComponent()) }
        let target = try target(body)
        await #expect(throws: URLError.self) { try await URLSessionMediaByteTransfer(transport:RangeFixture(body:body,failAfterBytes:2),chunkBytes:4).download(target:target,destinationURL:destination) }
        let partial = destination.appendingPathExtension("range-part")
        try Data((tampered ? "XYUNCOMMITTED" : "abUNCOMMITTED").utf8).write(to:partial)
        let resumed = RangeFixture(body:body)
        try await URLSessionMediaByteTransfer(transport:resumed,chunkBytes:4).download(target:target,destinationURL:destination)
        #expect(await resumed.ranges().first == (tampered ? "bytes=0-3" : "bytes=2-5"))
        #expect(try Data(contentsOf:destination) == body)
    }
    @Test func recoveredCompleteCheckpointAccepts416BodyOnlyAfterVerification() async throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at:destination.deletingLastPathComponent()) }
        let target = try target(body)
        do {
            let file = try RangeDownloadFile(destination:destination,target:target)
            let response = HTTPURLResponse(url:target.url,statusCode:200,httpVersion:nil,headerFields:["ETag":"\"version-1\""])!
            try file.accept(response,requestedStart:0,requestedEnd:9)
            try file.append(body); try file.finishResponse()
        }
        let transport = RangeFixture(body:body)
        try await URLSessionMediaByteTransfer(transport:transport,chunkBytes:4).download(target:target,destinationURL:destination)
        #expect(await transport.ranges().first == "bytes=10-13")
        #expect(try Data(contentsOf:destination) == body)
    }
    @Test func range416RequiresExactLocalSizeAndThenDigest() throws {
        let destination = try destination()
        defer { try? FileManager.default.removeItem(at:destination.deletingLastPathComponent()) }
        let target = try target(body)
        let file = try RangeDownloadFile(destination:destination,target:target)
        let complete = HTTPURLResponse(url:target.url,statusCode:416,httpVersion:nil,headerFields:["Content-Range":"bytes */10"])!
        #expect(throws: RangeDownloadError.invalidRange) { try file.accept(complete,requestedStart:0,requestedEnd:3) }
        let response = HTTPURLResponse(url:target.url,statusCode:200,httpVersion:nil,headerFields:[:])!
        try file.accept(response,requestedStart:0,requestedEnd:3); try file.append(body); try file.finishResponse()
        try file.accept(complete,requestedStart:10,requestedEnd:13); try file.finishResponse(); try file.publish(to:destination)
        #expect(try Data(contentsOf:destination) == body)
    }
}
private final class RangeProgressCapture: Sendable {
    private struct State: Sendable { var headers: [ResourceTransferAttemptProgress?] = []; var bodies: [ResourceTransferAttemptProgress?] = [] }
    private let state = Mutex(State())
    let hub: ResourceTransferProgressHub
    let id: UUID
    init(hub: ResourceTransferProgressHub, id: UUID) { self.hub = hub; self.id = id }
    var headers: [ResourceTransferAttemptProgress?] { state.withLock { $0.headers } }
    var bodies: [ResourceTransferAttemptProgress?] { state.withLock { $0.bodies } }
    func header() { let sample = hub.snapshot()[.download(id)]; state.withLock { $0.headers.append(sample) } }
    func body() { let sample = hub.snapshot()[.download(id)]; state.withLock { $0.bodies.append(sample) } }
}
private struct CapturedRangeTransport: RangeDownloadTransport {
    let base: RangeFixture
    let capture: RangeProgressCapture
    func stream(_ request: URLRequest, maximumBytes: Int64, receiveResponse: @escaping @Sendable (HTTPURLResponse) throws -> Void,
                consume: @escaping @Sendable (Data) throws -> Void) async throws -> RangeDownloadResponse {
        try await base.stream(request, maximumBytes: maximumBytes, receiveResponse: {
            try receiveResponse($0); capture.header()
        }, consume: { try consume($0); capture.body() })
    }
}

private actor RangeFixture: RangeDownloadTransport {
    let body: Data
    let failAfterBytes: Int?
    let fullResponse: Bool
    let etag: String
    var recorded: [URLRequest] = []
    init(body:Data,failAfterBytes:Int? = nil,fullResponse:Bool = false,etag:String = "\"version-1\"") {
        self.body = body; self.failAfterBytes = failAfterBytes; self.fullResponse = fullResponse; self.etag = etag
    }
    func ranges() -> [String] { recorded.compactMap { $0.value(forHTTPHeaderField:"Range") } }
    func ifRanges() -> [String] { recorded.compactMap { $0.value(forHTTPHeaderField:"If-Range") } }
    func stream(_ request:URLRequest,maximumBytes:Int64,receiveResponse:@escaping @Sendable (HTTPURLResponse)throws -> Void,consume:@escaping @Sendable (Data)throws -> Void) async throws -> RangeDownloadResponse {
        recorded.append(request)
        let header = try #require(request.value(forHTTPHeaderField:"Range") ?? (fullResponse ? "bytes=0-\(body.count-1)" : nil))
        let range = header.dropFirst(6).split(separator:"-").map { Int($0)! }
        if range[0] == body.count {
            let response = HTTPURLResponse(url:request.url!,statusCode:416,httpVersion:nil,headerFields:["Content-Range":"bytes */\(body.count)"])!
            try receiveResponse(response); try consume(Data("error body".utf8)); return .init(response: response)
        }
        let start = fullResponse ? 0 : range[0]
        let end = fullResponse ? body.count - 1 : min(body.count - 1,range[1])
        let headers = fullResponse ? ["ETag":etag] : ["ETag":etag,"Content-Range":"bytes \(start)-\(end)/\(body.count)"]
        let response = HTTPURLResponse(url:request.url!,statusCode:fullResponse ? 200 : 206,httpVersion:nil,headerFields:headers)!
        try receiveResponse(response)
        if let failAfterBytes { try consume(body.subdata(in:start..<min(end+1,start+failAfterBytes))); throw URLError(.networkConnectionLost) }
        try consume(body.subdata(in:start..<end+1)); return .init(response: response)
    }
}

struct RangeNativeTransportTests {
    @Test func sharedPriorityPromotionReachesRealRangeTransportWithoutASecondTransfer() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: "promoted-native-range-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = AccountWorkScheduler(), demand = ByteTransferDemand(priority: .background)
        let occupied = try await scheduler.acquire(.init(service: "mediaProvider", priority: .background, kind: .byteTransfer(.download)))
        let download = URLSessionMediaByteTransfer(session: session, scheduler: scheduler)
        let target = try target(), file = root.appending(path: "download")
        let queued = Task {
            try await NetworkWorkScope.$context.withValue(.init(service: "resources", priority: .background)) {
                try await ByteTransferWorkScope.$demand.withValue(demand) {
                    try await download.download(target: target, destinationURL: file)
                }
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while await scheduler.snapshot().waitingByteTransfers != 1 {
            try #require(ContinuousClock.now < deadline); try await Task.sleep(for: .milliseconds(10))
        }
        demand.promote(to: .interactive)
        try await queued.value
        #expect(try Data(contentsOf: file) == Data("abcdefghij".utf8))
        #expect(demand.observerCount == 0)
        let state = await scheduler.snapshot()
        #expect(state.activeDownloads == 1 && state.waitingByteTransfers == 0)
        _ = await scheduler.release(occupied)
        await scheduler.closeAndDrain()
    }

    @Test func nativeForegroundUploadAndDownloadShareDirectionalAndTotalLimits() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: "mixed-native-bytes-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "upload-source")
        try Data("file".utf8).write(to: source)
        let scheduler = AccountWorkScheduler()
        let upload = URLSessionResourcePlanExecutor(session: session, scheduler: scheduler)
        let download = URLSessionMediaByteTransfer(session: session, scheduler: scheduler)
        let plan = try ResourceTransferPlan(mode: .httpPut, url: #require(URL(string: "https://provider.invalid/blackhole")), expiresAt: .now.addingTimeInterval(60), expectedByteCount: 4)
        let target = try target(path: "blackhole")
        var tasks: [Task<Void, any Error>] = []
        for index in 0..<3 {
            tasks.append(Task { try await upload.upload(fileURL: source, plan: plan) })
            tasks.append(Task { try await download.download(target: target, destinationURL: root.appending(path: "download-\(index)")) })
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let state = await scheduler.snapshot()
            if state.activeUploads == 2 && state.activeDownloads == 2 && state.waitingByteTransfers == 2 { break }
            try #require(ContinuousClock.now < deadline); await Task.yield()
        }
        for task in tasks { task.cancel() }
        for task in tasks {
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        let drained = await scheduler.snapshot()
        #expect(drained.active == 0 && drained.waiting == 0)
        await scheduler.closeAndDrain()
    }

    @Test func foregroundAutomaticDownloadKeepsItsScopePriorityAndUserReservation() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appending(path: "priority-native-bytes-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = AccountWorkScheduler(), target = try target(path: "blackhole")
        let download = URLSessionMediaByteTransfer(session: session, scheduler: scheduler)
        let first = Task {
            try await NetworkWorkScope.$context.withValue(.init(service: "resources", priority: .background)) {
                try await download.download(target: target, destinationURL: root.appending(path: "automatic-1"))
            }
        }
        let second = Task {
            try await NetworkWorkScope.$context.withValue(.init(service: "resources", priority: .background)) {
                try await download.download(target: target, destinationURL: root.appending(path: "automatic-2"))
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while await scheduler.snapshot().waitingByteTransfers != 1 {
            try #require(ContinuousClock.now < deadline); await Task.yield()
        }
        let user = Task { try await download.download(target: target, destinationURL: root.appending(path: "user")) }
        while await scheduler.snapshot().activeDownloads != 2 {
            try #require(ContinuousClock.now < deadline); await Task.yield()
        }
        let admitted = await scheduler.snapshot()
        #expect(admitted.activeBackgroundTransfers == 1 && admitted.waitingByteTransfers == 1)
        for task in [first, second, user] { task.cancel() }
        for task in [first, second, user] { await #expect(throws: CancellationError.self) { try await task.value } }
        #expect(await scheduler.snapshot().active == 0)
        await scheduler.closeAndDrain()
    }
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeRangeProtocol.self]
        return URLSession(configuration: configuration)
    }
    private func target(path:String = "range",expiry:Date = .now.addingTimeInterval(60)) throws -> ClientMediaTransferTarget {
        let bytes = Data("abcdefghij".utf8)
        return try .init(downloadPlan: .init(mode:.httpGet,url:URL(string:"https://provider.invalid/\(path)")!,expiresAt:expiry,expectedByteCount:10,checksum:.init(value:SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined())))
    }
    @Test func native206StreamAndCancelledTaskReleasePhysicalBytePermit() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appending(path:"native-range-\(UUID())")
        defer { try? FileManager.default.removeItem(at:root) }
        let scheduler = AccountWorkScheduler()
        let diagnostics = NetworkDiagnostics()
        let transfer = URLSessionMediaByteTransfer(session:session,scheduler:scheduler, diagnostics:diagnostics)
        try await transfer.download(target:target(),destinationURL:root.appending(path:"verified"))
        #expect(try Data(contentsOf:root.appending(path:"verified")) == Data("abcdefghij".utf8))
        #expect(await scheduler.snapshot().active == 0)
        await #expect(throws: RangeDownloadError.invalidRange) {
            try await transfer.download(target: target(path: "invalid-range"), destinationURL: root.appending(path: "invalid"))
        }
        #expect(await scheduler.snapshot().active == 0)
        let blockedTarget = try target(path:"blackhole")
        let task = Task { try await transfer.download(target:blockedTarget,destinationURL:root.appending(path:"cancelled")) }
        try await Task.sleep(for:.milliseconds(20)); task.cancel()
        do { try await task.value; Issue.record("must cancel") } catch is CancellationError {}
        #expect(await scheduler.snapshot().active == 0)
        #expect(!FileManager.default.fileExists(atPath:root.appending(path:"cancelled").path))
        #expect(diagnostics.snapshot().resources.first?.response == .partialResponse)
        #expect(diagnostics.snapshot().resources.last?.cancelled == true)
        #expect(diagnostics.snapshot().resources.allSatisfy { $0.bodyBytesSent >= 0 && $0.bodyBytesReceived >= 0 })
    }
    @Test func uploadDropsBoundedResponseAndDrainsCancellation() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appending(path:"native-upload-\(UUID())")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let file = directory.appending(path:"source")
        try Data("file".utf8).write(to:file); defer { try? FileManager.default.removeItem(at:directory) }
        let scheduler = AccountWorkScheduler()
        let diagnostics = NetworkDiagnostics()
        let executor = URLSessionResourcePlanExecutor(session:session,scheduler:scheduler,diagnostics:diagnostics)
        let success = try ResourceTransferPlan(mode:.httpPut,url:URL(string:"https://provider.invalid/upload")!,expiresAt:.now.addingTimeInterval(60),expectedByteCount:4)
        try await executor.upload(fileURL:file,plan:success)
        #expect(diagnostics.snapshot().resources.last?.mode == .upload)
        #expect(diagnostics.snapshot().resources.last?.response == .successStatus)
        let part = try ResourceTransferPlan(mode:.httpPartPut,url:success.url,expiresAt:success.expiresAt,
            expectedByteCount:2,byteRange:.init(lowerBound:1,upperBound:2),partNumber:1)
        await #expect(throws: ClientMediaTransferError.byteCountMismatch) { try await executor.upload(fileURL: file, plan: part) }
        let slice = directory.appending(path: "prepared-part")
        try Data("il".utf8).write(to: slice)
        try await NetworkWorkScope.$context.withValue(.init(service:"mediaProvider",isRetry:true)) {
            try await executor.upload(fileURL:slice,plan:part)
        }
        #expect(diagnostics.snapshot().resources.last?.mode == .multipartUpload)
        #expect(diagnostics.snapshot().resources.last?.retryAttempt == true)

        #expect(await scheduler.snapshot().active == 0)
        let tooLarge = try ResourceTransferPlan(mode:.httpPut,url:URL(string:"https://provider.invalid/large-upload-response")!,expiresAt:.now.addingTimeInterval(60),expectedByteCount:4)
        await #expect(throws:RangeDownloadError.responseTooLarge) { try await executor.upload(fileURL:file,plan:tooLarge) }
        #expect(await scheduler.snapshot().active == 0)
        let blocked = try ResourceTransferPlan(mode:.httpPut,url:URL(string:"https://provider.invalid/blackhole")!,expiresAt:.now.addingTimeInterval(60),expectedByteCount:4)
        let task = Task { try await executor.upload(fileURL:file,plan:blocked) }
        try await Task.sleep(for:.milliseconds(20)); task.cancel()
        do { try await task.value; Issue.record("must cancel") } catch is CancellationError {}
        #expect(await scheduler.snapshot().active == 0)
    }
    @Test func nativeRangeResponseStagesAndRetryScopeAreObservedAtCompletion() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let diagnostics = NetworkDiagnostics()
        let transport = URLSessionRangeDownloadTransport(session:session, diagnostics:diagnostics)
        for (path,status) in [("full-response",200),("unsatisfied",416)] {
            var request = URLRequest(url:URL(string:"https://provider.invalid/\(path)?signature=secret")!)
            request.setValue("bytes=2-5",forHTTPHeaderField:"Range")
            let transfer = try await NetworkWorkScope.$context.withValue(.init(service:"mediaProvider",isRetry:true)) {
                try await transport.stream(request, maximumBytes:20, receiveResponse:{ response in
                    #expect(response.statusCode == status)
                }, consume:{ _ in })
            }
            transfer.record()
        }
        #expect(diagnostics.snapshot().resources.map(\.response) == [.fullResponseForRange,.rangeUnsatisfied])
        #expect(diagnostics.snapshot().resources.allSatisfy { $0.retryAttempt && !$0.failed })
    }
}
private final class NativeRangeProtocol: URLProtocol,@unchecked Sendable {
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.url?.path != "/blackhole" else { return }
        let bytes:Data
        let response:HTTPURLResponse
        if request.httpMethod == "PUT" {
            bytes = request.url?.path == "/large-upload-response" ? Data(repeating:1,count:600 * 1024) : Data()
            response = HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:[:])!
        } else if request.url?.path.hasPrefix("/rebuild") == true {
            bytes = Data((request.url?.path == "/rebuild-corrupt" ? "abcdefghXX" : "abcdefghij").utf8)
            response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["ETag": request.url?.path == "/rebuild-changed" ? "\"version-2\"" : "\"version-1\""])!
        } else if request.url?.path == "/full-response" || request.url?.path == "/unsatisfied" {
            bytes = Data()
            response = HTTPURLResponse(url:request.url!,statusCode:request.url?.path == "/full-response" ? 200 : 416,httpVersion:nil,headerFields:[:])!
        } else {
            let body = Data("abcdefghij".utf8)
            let range = request.value(forHTTPHeaderField:"Range")!.dropFirst(6).split(separator:"-").map { Int($0)! }
            let start = range[0],end = min(9,range[1])
            bytes = body.subdata(in:start..<end+1)
            response = HTTPURLResponse(url:request.url!,statusCode:206,httpVersion:nil,headerFields:["Content-Range": request.url?.path == "/invalid-range" ? "bytes invalid" : "bytes \(start)-\(end)/10","ETag":"\"native-1\""])!
        }
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        if !bytes.isEmpty { client?.urlProtocol(self,didLoad:bytes) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

struct VerifiedMediaRangeTests {
    private struct PlaybackResolver: ClientMediaDownloadTargetResolver {
        let target: ClientMediaTransferTarget
        func resolveDownloadTarget(mediaID: MediaID, message: MediaMessageLocation?) async throws -> ClientMediaTransferTarget { target }
    }

    @Test(.timeLimit(.minutes(1))) func accountPlaybackAndManualDownloadShareOneFileAndRevokeTogether() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let message = MediaMessageLocation(roomID: .init(uuid: UUID()), messageID: .init(uuid: UUID()))
        let user = UserID(uuid: UUID())
        let store = try GRDBLocalSyncStore(databaseURL: root.appending(path: "im.sqlite"),
            installationBinding: .init(value: UUID()), userID: user)
        let scope = AccountStorageScope(incarnation: UUID(), accountID: user, directory: root,
                                       cacheDirectory: root.appending(path: "cache"))
        let body = Data(repeating: 12, count: width * 2 + 9)
        let plan = try target(body, signature: "secret")
        let descriptor = try ResourceDescriptor(key: .init(home: .room(message.roomID), mediaID: media.mediaID), revision: 1,
            displayName: .init("clip.mp4"), contentType: "video/mp4", byteCount: Int64(body.count),
            checksum: plan.checksum, state: .ready)
        try await store.indexResource(descriptor, reference: .message(message, ordinal: 0), businessRevision: 1)
        let transport = RangeFixture(body: body)
        let center = try await ResourceCenter.make(scope: scope, store: store)
        let network = ClientMediaDownloadService(targetResolver: PlaybackResolver(target: plan),
            byteTransfer: URLSessionMediaByteTransfer(transport: transport))
        let cache = try await center.downloadCache(using: network)
        let stream = try #require(try await cache.playback(media, message: message))
        let tail = Int64(2 * width)..<Int64(body.count)
        try await stream.read(tail) { data in #expect(data == Data(repeating: 12, count: 9)) }
        #expect(await transport.recorded.count == 1)
        _ = try await center.prepareMessageDownload(mediaID: media.mediaID, message: message)
        let local = try await cache.download(media, message: message)
        let lease = try await local.borrowFile()
        #expect(try Data(contentsOf: lease.fileURL) == body)
        await lease.release()
        try await stream.read(1..<7) { data in #expect(data == Data(repeating: 12, count: 6)) }
        #expect(await transport.recorded.count == 3)
        try await cache.discard(media.mediaID)
        for await _ in stream.invalidated { break }
        await #expect(throws: (any Error).self) {
            try await stream.read(tail) { _ in Issue.record("revoked playback returned data") }
        }
        await stream.close()
        await center.close()
        try await store.close()
    }

    let width = Int(ResourceBlockManifest.blockByteCount)

    private func target(_ bytes: Data, signature: String) throws -> ClientMediaTransferTarget {
        var hasher = ResourceBlockHasher()
        try hasher.update(bytes)
        let checksum = try ResourceChecksum(sha256WireBytes: Data(SHA256.hash(data: bytes)))
        return try .init(downloadPlan: .init(mode: .httpGet,
            url: URL(string: "https://provider.invalid/object?signature=\(signature)")!,
            expiresAt: Date().addingTimeInterval(120), expectedByteCount: Int64(bytes.count), checksum: checksum,
            blockManifest: hasher.manifest(verifiedChecksum: checksum)))
    }

    @Test func seekRestartAndRotatedSignatureOnlyFetchTheMissing38MiB() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "movie")
        let data = Data((0..<50).flatMap { [UInt8](repeating: UInt8($0), count: width) })
        let original = try target(data, signature: "secret-first")
        let first = RangeFixture(body: data)
        let reader = URLSessionMediaByteTransfer(transport: first)
        for interval in [0..<Int64(8 * width), Int64(46 * width)..<Int64(data.count)] {
            try await reader.readVerified(target: original, destination: file, range: interval) { _ in }
        }
        #expect(await first.recorded.count == 12)
        let metadata = try String(contentsOf: file.appendingPathExtension("range-journal"), encoding: .utf8)
        #expect(!metadata.contains("secret-first"))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let fresh = try target(data, signature: "secret-next")
        let second = RangeFixture(body: data)
        let transfer = URLSessionMediaByteTransfer(transport: second)
        let expected = [Int64(8 * width)..<Int64(46 * width)]
        #expect(try await transfer.missingRanges(target: fresh, destination: file) == expected)
        try await transfer.download(target: fresh, destinationURL: file)
        #expect(await second.ranges() == (8..<46).map { "bytes=\($0 * width)-\(($0 + 1) * width - 1)" })
        #expect(try Data(contentsOf: file) == data)
        try await transfer.download(target: fresh, destinationURL: file)
        #expect(await second.recorded.count == 38)
    }

    @Test func ignoredRangeRebuildsFromZeroAndRepairsOnlyTheDamagedBlock() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "object")
        let body = Data(repeating: 4, count: 2 * width + 17)
        let plan = try target(body, signature: "first")
        let whole = RangeFixture(body: body, fullResponse: true)
        try await URLSessionMediaByteTransfer(transport: whole).download(target: plan, destinationURL: file)
        #expect(try Data(contentsOf: file) == body)
        #expect(await whole.recorded.count == 2)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seek(toOffset: UInt64(width + 4))
        try handle.write(contentsOf: Data([5]))
        try handle.close()
        let repair = RangeFixture(body: body), transfer = URLSessionMediaByteTransfer(transport: repair)
        try await transfer.recoverStaging(target: plan, destination: file)
        try await transfer.download(target: plan, destinationURL: file)
        #expect(await repair.ranges() == ["bytes=\(width)-\(2 * width - 1)"])
        #expect(try Data(contentsOf: file) == body)
    }

    @Test func corruptBlocksCannotReachThePlayerAndBackgroundCanSupplyTheTail() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "object"), inbox = root.appending(path: "inbox")
        let data = Data(repeating: 7, count: width + 19), plan = try target(data, signature: "s")
        let bad = URLSessionMediaByteTransfer(transport: RangeFixture(body: Data(repeating: 3, count: data.count)))
        await #expect(throws: ClientMediaTransferError.checksumMismatch) {
            try await bad.readVerified(target: plan, destination: file, range: 0..<2) { _ in Issue.record("unverified data") }
        }
        let wire = RangeFixture(body: data)
        let transfer = URLSessionMediaByteTransfer(transport: wire)
        let tail = try ResourceByteRange(lowerBound: Int64(width), upperBound: Int64(data.count - 1))
        try Data(data.suffix(19)).write(to: inbox)
        try await transfer.commitBackground(target: plan, range: tail, destination: file, inbox: inbox)
        try await transfer.readVerified(target: plan, destination: file, range: Int64(width+1)..<Int64(width+7)) { bytes in
            #expect(bytes == Data(repeating: 7, count: 6))
        }
        #expect(await wire.recorded.isEmpty)
        try await transfer.download(target: plan, destinationURL: file)
        #expect(await wire.ranges() == ["bytes=0-\(width-1)"])
        #expect(try Data(contentsOf: file) == data)
    }
}
