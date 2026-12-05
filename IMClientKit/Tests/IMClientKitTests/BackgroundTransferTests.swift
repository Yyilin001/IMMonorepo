import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

// These cases exercise the process-wide disk budget and its aggregate counters.
// Running them concurrently lets another case change the very snapshot under test.
@Suite("Background task adoption and opaque handoff", .serialized, .timeLimit(.minutes(1)))
struct BackgroundTransferTests {
    @Test(arguments: [(true,200,true,true),(true,409,true,true),(true,500,true,false),(true,200,false,false),(false,200,true,false),(false,409,true,false)])
    func wholeReceiptAdvancesToVerificationWithoutRepeatingPut(whole: Bool, status: Int, correctOrigin: Bool, finalize: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "whole-receipt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBLocalSyncStore(databaseURL: root.appending(path: "IM.sqlite"), installationBinding: .init(value: UUID()), userID: .init(uuid: UUID()))
        let id = UUID(), owner = UUID(), sessionID = try await store.backgroundSessionID(), room = RoomID(uuid: UUID())
        let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()),
            usage: .messageAttachment(room), contentType: "text/plain", byteCount: 4,
            checksum: .init(value: String(repeating: "a", count: 64)), clientModes: [whole ? .httpPut : .httpPartPut])
        _ = try await store.prepareMetadataResourceTransfer(id: id, request: request, localAssetID: .init(id))
        let session = try ResourceUploadSession(locator: .init(home: .room(room), sessionID: .init(uuid: UUID())),
            mediaID: request.mediaID, generation: 1, state: .created, resourceState: .pending, expiresAt: Date().addingTimeInterval(600))
        try await store.saveResourceSession(session, for: id)
        _ = try #require(try await store.claimResourceStep(id: id, owner: owner, now: Date()))
        let mapping = BackgroundTaskMapping(id: UUID(), sessionID: sessionID, jobID: id, activationID: UUID(),
            sourceToken: UUID(), taskIdentifier: 1, partNumber: whole ? nil : 1, expectedBytes: 4,
            expiresAt: Date().addingTimeInterval(300), originDigest: "expected-origin")
        try await store.installBackgroundMapping(mapping, resourceOwner: owner)
        let receipt = BackgroundTransferResult(mappingID: mapping.id, taskIdentifier: 1, statusCode: status,
            errorCode: nil, sentBytes: status == 409 ? 0 : 4, originDigest: correctOrigin ? mapping.originDigest : "other-origin")
        #expect(try await store.completeBackgroundMapping(mapping, result: receipt))
        let job = try #require(try await store.resourceTransfer(id: id))
        #expect(job.nextAction == (finalize ? .finalize : .status))
        #expect(job.stage != .ready) // Provider response never commits the business operation.
        #expect(try await store.completeBackgroundMapping(mapping, result: receipt) == false)
        try await store.close()
    }

    @Test func lockedColdUploadActivityAccountsForUnmappedWorkAndWaitsForUnlock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBLocalSyncStore(databaseURL: root.appendingPathComponent("IM.sqlite"),
            installationBinding: .init(value: UUID()), userID: .init(uuid: UUID()))
        let files = try await makeBackgroundTestFiles(store: store, root: root)
        let driver = BackgroundDriver(tasks: [.init(identifier: 7, mappingID: nil)])
        await driver.setProtection(false)
        let scheduler = AccountWorkScheduler()
        let coordinator = try BackgroundTransferCoordinator(sessionID: UUID(), activationID: UUID(), store: store,
            scheduler: scheduler, driver: driver, files: files, root: root)
        let worker = Task { try await coordinator.run() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await driver.protectionChecks == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        await driver.setProtection(false)
        while await driver.protectionChecks < 2, !(await driver.entered), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await driver.protectionChecks >= 2)
        #expect(await driver.entered == false)
        #expect(await scheduler.snapshot().active == 1)
        await driver.setProtection(true)
        await driver.waitForDrain()
        #expect(await scheduler.snapshot().active == 1)
        await driver.finishDrain()
        worker.cancel()
        let result = await worker.result
        if case .failure(let error) = result { #expect(error is CancellationError) }
        else { Issue.record("The account activity should end only on explicit cancellation") }
        #expect(await scheduler.snapshot().active == 0)
        await coordinator.close(); await files.close(); try await store.close()
    }

    @Test(arguments: [false, true]) func coldAdoptionHonorsDurableUserPauseBeforeResumingOSWork(initiallyLocked: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cold-upload-pause-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBLocalSyncStore(databaseURL: root.appending(path: "IM.sqlite"), installationBinding: .init(value: UUID()), userID: .init(uuid: UUID()))
        let id = UUID(), owner = UUID(), sessionID = try await store.backgroundSessionID(), room = RoomID(uuid: UUID())
        let request = try ResourceUploadRequest(operationID: .init(uuid: UUID()), mediaID: .init(uuid: UUID()), usage: .messageAttachment(room), contentType: "text/plain", byteCount: 4, checksum: .init(value: String(repeating: "a", count: 64)), clientModes: [.httpPartPut])
        _ = try await store.prepareMetadataResourceTransfer(id: id, request: request, localAssetID: .init(id))
        let session = try ResourceUploadSession(locator: .init(home: .room(room), sessionID: .init(uuid: UUID())), mediaID: request.mediaID, generation: 1, state: .created, resourceState: .pending, expiresAt: .distantFuture)
        try await store.saveResourceSession(session, for: id)
        _ = try await store.claimResourceStep(id: id, owner: owner, now: Date())
        let mapping = BackgroundTaskMapping(id: UUID(), sessionID: sessionID, jobID: id, activationID: UUID(), sourceToken: UUID(), taskIdentifier: 7, partNumber: 1, expectedBytes: 4, expiresAt: .distantFuture, originDigest: "controlled")
        try await store.installBackgroundMapping(mapping, resourceOwner: owner)
        let files = try await makeBackgroundTestFiles(store: store, root: root)
        let asset = try await files.importOriginal(data: Data([1,2,3,4]), id: .init(), displayName: .init("part.bin"), contentType: .init("application/octet-stream"), purpose: .personalAvatar, maximumBytes: 4, maximumSelections: 1)
        let lease = try await files.borrowSelection(asset.id)
        let copy = try await files.makeBackgroundUploadSource(from: lease, sessionID: sessionID, id: mapping.sourceToken, range: .init(lowerBound: 0, upperBound: 3))
        await lease.release()
        try await store.requestManagedUploadPause(id)
        let driver = BackgroundDriver(tasks: [.init(identifier: 7, mappingID: mapping.id, suspended: true)])
        let scheduler = AccountWorkScheduler()
        let coordinator = try BackgroundTransferCoordinator(sessionID: sessionID, activationID: UUID(), store: store, scheduler: scheduler, driver: driver, files: files, root: root)
        if initiallyLocked {
            await driver.setProtection(false)
            await #expect(throws: BackgroundTransferError.protectedDataUnavailable) { try await coordinator.initialize() }
            #expect(await driver.tasks().first?.suspended == true)
            #expect(await scheduler.snapshot().active == 1)
            await #expect(throws: BackgroundTransferError.protectedDataUnavailable) { try await coordinator.initialize() }
            #expect(await scheduler.snapshot().active == 1)
            await driver.setProtection(true)
        }
        let adoption = Task { try await coordinator.initialize() }
        await driver.waitForDrain()
        #expect(await driver.tasks().first?.suspended == true)
        #expect(await scheduler.snapshot().active == 1)
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(try await files.snapshot().backgroundReservedBytes > 0)
        await #expect(throws: ResourceTransferManagementError.actionUnavailable) { try await store.resumeManagedResourceTransfer(.upload(id)) }
        await driver.finishDrain(); try await adoption.value
        #expect(await scheduler.snapshot().active == 0)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try await files.snapshot().backgroundReservedBytes == 0)
        let job = try #require(try await store.resourceTransfer(id: id))
        #expect(job.control == .pause && !job.cancellationRequested && job.session?.locator == session.locator)
        #expect(try await store.dueResourceTransfers(now: .distantFuture).isEmpty)
        await coordinator.close(); await files.close(); try await store.close()
    }

    @Test(arguments: [false, true]) func stagingBusinessFailureDoesNotCountAsQuotaRejection(sameFailureType: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let before = ResourceStagingBudget.snapshot()
        #expect(throws: (any Error).self) {
            try ResourceStagingBudget.withCopy(directory: root, additionalBytes: 1) {
                if sameFailureType { throw ResourceStagingBudget.Failure.exceeded }
                throw ClientMediaTransferError.fileSystemFailure
            }
        }
        let after = ResourceStagingBudget.snapshot()
        #expect(after.capacityRejections == before.capacityRejections)
        #expect(after.rootLimitRejections == before.rootLimitRejections)
        #expect(after.lastObservedBytes != nil)
    }
    @Test func unknownStagingRootRejectsWithoutEnteringCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ResourceStagingBudget.withCopy(directory: root, additionalBytes: 1) { }
        #expect(ResourceStagingBudget.snapshot().lastObservedBytes != nil)
        // The registered directory is replaced by a non-enumerable file.
        try FileManager.default.removeItem(at: root)
        try Data([1]).write(to: root)
        let before = ResourceStagingBudget.snapshot()
        var entered = false
        #expect(throws: ResourceStagingBudget.Failure.usageUnavailable) {
            try ResourceStagingBudget.withCopy(directory: root, additionalBytes: 1) { entered = true }
        }
        let after = ResourceStagingBudget.snapshot()
        #expect(!entered && after.lastObservedBytes == nil)
        #expect(after.unavailableUsageRejections == before.unavailableUsageRejections + 1)
        #expect(after.capacityRejections == before.capacityRejections)
        #expect(after.observedPeakBytes == before.observedPeakBytes)
    }
    @Test(arguments: [false, true]) func stagingBudgetCountsSourceAndOSCopyAcrossDirectories(backgroundFirst: Bool) throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let originals=root.appendingPathComponent("originals"),background=root.appendingPathComponent("background")
        let sources=background.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at:originals,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:sources,withIntermediateDirectories:true)
        let original=originals.appendingPathComponent("source"),copy=sources.appendingPathComponent(UUID().uuidString)
        try Data().write(to:original);try Data().write(to:copy)
        let a=try FileHandle(forWritingTo:original),b=try FileHandle(forWritingTo:copy)
        try a.truncate(atOffset:400*1024*1024);try b.truncate(atOffset:50*1024*1024)
        try a.close();try b.close()
        try ResourceStagingBudget.register(directory:originals)
        // The same source is visible from an ordinary root and the background
        // root. Registration order must not discard its OS-copy reservation.
        if backgroundFirst { try ResourceStagingBudget.register(directory:background,background:true) }
        try ResourceStagingBudget.register(directory:sources)
        if !backgroundFirst { try ResourceStagingBudget.register(directory:background,background:true) }
        // 400 MiB originals + 50 MiB source + 50 MiB conservative system copy.
        #expect(throws:ResourceStagingBudget.Failure.exceeded) {
            try ResourceStagingBudget.withCopy(directory:background,additionalBytes:8*1024*1024,background:true) { }
        }
        try FileManager.default.removeItem(at:copy)
        try ResourceStagingBudget.withCopy(directory:background,additionalBytes:8*1024*1024,background:true) { }
    }
    @Test func simultaneousBackgroundCopiesCannotOverbookGlobalBudget() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let originals=root.appendingPathComponent("originals"),background=root.appendingPathComponent("background"),sources=background.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at:originals,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:sources,withIntermediateDirectories:true)
        let original=originals.appendingPathComponent("source");try Data().write(to:original)
        let file=try FileHandle(forWritingTo:original);try file.truncate(atOffset:480*1024*1024);try file.close()
        try ResourceStagingBudget.register(directory:originals)
        let copies=(0..<2).map { _ in Task.detached { () -> Bool in
            do {
                try ResourceStagingBudget.withCopy(directory:background,additionalBytes:12*1024*1024,background:true) {
                    let copy=sources.appendingPathComponent(UUID().uuidString);try Data().write(to:copy)
                    let handle=try FileHandle(forWritingTo:copy);try handle.truncate(atOffset:12*1024*1024);try handle.close()
                }
                return true
            } catch { return false }
        } }
        var admitted=0
        for copy in copies { if await copy.value { admitted += 1 } }
        #expect(admitted==1)
    }
    @Test func stableSessionSurvivesAccountStoreRestart() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let binding=LocalInstallationBinding(value:UUID()),url=root.appendingPathComponent("db.sqlite")
        let first=try GRDBLocalSyncStore(databaseURL:url,installationBinding:binding)
        let id=try await first.backgroundSessionID()
        let restarted=try GRDBLocalSyncStore(databaseURL:url,installationBinding:binding)
        #expect(try await restarted.backgroundSessionID()==id)
    }
    @Test func orphanAdoptionRetainsSlotUntilActualDrain() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try GRDBLocalSyncStore(databaseURL:root.appendingPathComponent("db.sqlite"),installationBinding:.init(value:UUID()))
        let driver=BackgroundDriver(tasks:[.init(identifier:1,mappingID:UUID())])
        let scheduler=AccountWorkScheduler(configuration:.init(byteTransferLimit:1)),diagnostics=NetworkDiagnostics()
        let files=try await makeBackgroundTestFiles(store:store,root:root)
        let coordinator=try BackgroundTransferCoordinator(sessionID:UUID(),activationID:UUID(),store:store,scheduler:scheduler,driver:driver,files:files,root:root,diagnostics:diagnostics)
        let initTask=Task { try await coordinator.initialize() }
        await driver.waitForDrain()
        #expect(await scheduler.snapshot().active==1)
        #expect(diagnostics.snapshot().backgrounds.isEmpty)
        let pending=Task { try await scheduler.acquire(.init(service:"other",kind:.byteTransfer(.upload))) }
        while await scheduler.snapshot().waiting==0 { await Task.yield() }
        #expect(await scheduler.snapshot().active==1)
        await driver.finishDrain()
        try await initTask.value
        let cancellation = diagnostics.snapshot().backgrounds.compactMap(\.cancellationToPermitRelease)
        #expect(cancellation.count == 1 && cancellation.allSatisfy { $0.isFinite && $0 >= 0 })
        let permit=try await pending.value
        #expect(await scheduler.snapshot().active==1)
        _ = await scheduler.release(permit)
        #expect(await driver.wakeInstalled)
        await coordinator.close()
        #expect(await scheduler.snapshot().active==0)
        await files.close();try await store.close()
    }
    @Test(arguments:[(false,false),(true,false),(true,true)]) func missingSystemTaskReconcilesSameIdentityWithoutReadyProof(hasReceipt:Bool,lockedCompletion:Bool) async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try GRDBLocalSyncStore(databaseURL:root.appendingPathComponent("db.sqlite"),installationBinding:.init(value:UUID()),userID:.init(uuid:UUID()))
        let id=UUID(),owner=UUID(),sessionID=try await store.backgroundSessionID(),room=RoomID(uuid:UUID())
        let request=try ResourceUploadRequest(operationID:.init(uuid:UUID()),mediaID:.init(uuid:UUID()),usage:.messageAttachment(room),contentType:"text/plain",byteCount:4,checksum:.init(value:String(repeating:"a",count:64)),clientModes:[.httpPartPut])
        _ = try await store.prepareMetadataResourceTransfer(id:id,request:request,localAssetID: .init(id))
        let session=try ResourceUploadSession(locator:.init(home:.room(room),sessionID:.init(uuid:UUID())),mediaID:request.mediaID,generation:1,state:.created,resourceState:.pending,expiresAt:Date().addingTimeInterval(600))
        try await store.saveResourceSession(session,for:id)
        _ = try await store.claimResourceStep(id:id,owner:owner,now:Date())
        let mapping=BackgroundTaskMapping(id:UUID(),sessionID:sessionID,jobID:id,activationID:UUID(),sourceToken:UUID(),taskIdentifier:7,partNumber:1,expectedBytes:4,expiresAt:Date().addingTimeInterval(600),originDigest:"origin")
        try await store.installBackgroundMapping(mapping,resourceOwner:owner)
        let inbox=try BackgroundResultInbox(root:root,sessionID:sessionID)
        let folder=inbox.directory.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let copy=folder.appendingPathComponent(mapping.sourceToken.uuidString)
        let files=try await makeBackgroundTestFiles(store:store,root:root)
        let original=try await files.importOriginal(data:Data([1,2,3,4]),id:.init(),displayName:.init("part.bin"),contentType:.init("application/octet-stream"),purpose:.personalAvatar,maximumBytes:4,maximumSelections:1)
        let originalUse=try await files.borrowSelection(original.id)
        _ = try await files.makeBackgroundUploadSource(from:originalUse,sessionID:sessionID,id:mapping.sourceToken,range:.init(lowerBound:0,upperBound:3))
        await originalUse.release()
        try Data([0xff]).write(to: inbox.directory.appending(path: UUID().uuidString + ".result"))
        if hasReceipt { try inbox.write(.init(mappingID:mapping.id,taskIdentifier:7,statusCode:200,errorCode:nil,sentBytes:4,originDigest:"origin",receivedBytes:2)) }
        let driver=BackgroundDriver(tasks:lockedCompletion ? [.init(identifier:7,mappingID:mapping.id)] : []),scheduler=AccountWorkScheduler()
        let diagnostics=NetworkDiagnostics()
        let coordinator=try BackgroundTransferCoordinator(sessionID:sessionID,activationID:UUID(),store:store,scheduler:scheduler,driver:driver,files:files,root:root,diagnostics:diagnostics)
        try await coordinator.initialize()
        var activity:Task<Void,any Error>?
        if lockedCompletion {
            activity=Task { try await coordinator.run() }
            await driver.setProtection(false)
            await driver.completeSystemTask(7)
            for _ in 0..<30 { await Task.yield() }
            #expect(try await store.activeBackgroundMappings(session:sessionID).count==1)
            #expect(try inbox.results().count==1)
            #expect(await scheduler.snapshot().active==1)
            await driver.setProtection(true)
            for try await job in store.resourceTransferUpdates(id:id) { if job?.nextAction == .status { break } }
        }
        // The business status commit wakes readers before the file-owner hop
        // finishes physical cleanup. Join reconciliation before asserting
        // unlink/capacity effects; status is not a file-deletion receipt.
        try await coordinator.cancel(jobID:UUID())
        let restored=try #require(await store.resourceTransfer(id:id))
        #expect(restored.request.operationID==request.operationID && restored.request.mediaID==request.mediaID)
        #expect(restored.nextAction == .status && restored.stage != .ready)
        #expect(try await store.activeBackgroundMappings(session:sessionID).isEmpty)
        #expect(!FileManager.default.fileExists(atPath:copy.path))
        #expect(try inbox.results().isEmpty)
        #expect(diagnostics.snapshot().backgroundRecorded == 1)
        let metric=try #require(diagnostics.snapshot().backgrounds.first)
        #expect(metric.completionObserved == hasReceipt)
        #expect(metric.bodyBytesSent == (hasReceipt ? 4 : nil))
        #expect(metric.bodyBytesReceived == (hasReceipt ? 2 : nil))
        activity?.cancel();_ = await activity?.result
        await coordinator.close()
        // A late duplicate callback/inbox delivery after account restart cannot
        // recount a tombstoned system task or turn status into Ready proof.
        try inbox.write(.init(mappingID:mapping.id,taskIdentifier:7,statusCode:200,errorCode:nil,
            sentBytes:4,originDigest:"origin",receivedBytes:2))
        let restarted=try BackgroundTransferCoordinator(sessionID:sessionID,activationID:UUID(),store:store,
            scheduler:scheduler,driver:driver,files:files,root:root,diagnostics:diagnostics)
        try await restarted.initialize()
        #expect(diagnostics.snapshot().backgroundRecorded == 1)
        #expect(try inbox.results().isEmpty)
        #expect(try await store.completeBackgroundMapping(mapping,result:nil) == false)
        await restarted.close()
        await files.close();try await store.close()
    }
    @Test(arguments: [(false,false,false,false),(true,false,false,false),(false,true,false,false),(false,true,true,false),(false,false,false,true)]) func taskResumesOnlyAfterDurableMapAndCancellationPreservesOriginalJob(expiresWithoutCallback: Bool, pauseDrain: Bool, userPause: Bool, whole: Bool) async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let store=try GRDBLocalSyncStore(databaseURL:root.appendingPathComponent("db.sqlite"),installationBinding:.init(value:UUID()),userID:.init(uuid:UUID()))
        let source=root.appendingPathComponent("original");try Data([1,2,3,4]).write(to:source)
        let id=UUID(),owner=UUID(),sessionID=try await store.backgroundSessionID(),room=RoomID(uuid:UUID())
        let request=try ResourceUploadRequest(operationID:.init(uuid:UUID()),mediaID:.init(uuid:UUID()),usage:.messageAttachment(room),contentType:"text/plain",byteCount:4,checksum:.init(value:ResourceFileDigest.sha256(fileURL:source,expectedByteCount:4)),clientModes:whole ? [.httpPut] : [.httpPartPut])
        _ = try await store.prepareMetadataResourceTransfer(id:id,request:request,localAssetID: .init(id))
        let session=try ResourceUploadSession(locator:.init(home:.room(room),sessionID:.init(uuid:UUID())),mediaID:request.mediaID,generation:1,state:.created,resourceState:.pending,expiresAt:Date().addingTimeInterval(600))
        try await store.saveResourceSession(session,for:id)
        let job=try #require(await store.claimResourceStep(id:id,owner:owner,now:Date()))
        let expiry=Date().addingTimeInterval(expiresWithoutCallback ? 1 : 300)
        let grant=try ResourceBackgroundAuthorization(id:UUID(),sessionID:session.locator.sessionID,generation:1,
            mediaID:request.mediaID,scope:whole ? .whole(byteCount:4,checksum:request.checksum) : .part(number:1),issuedAt:Date(),expiresAt:expiry)
        let plan=try ResourceTransferPlan(mode:whole ? .httpPut : .httpPartPut,url:URL(string:"https://provider.invalid/signed-object")!,
            headers:[.init(name:"Content-Type",value:"text/plain")],expiresAt:expiry,expectedByteCount:4,
            byteRange:whole ? nil : .init(lowerBound:0,upperBound:3),partNumber:whole ? nil : 1,
            checksum:whole ? request.checksum : nil,backgroundAuthorization:grant)
        let driver=BackgroundEnqueueDriver(store:store,sessionID:sessionID,pauseDrain:pauseDrain),scheduler=AccountWorkScheduler(),writer=BackgroundProtectionRecorder()
        let files=try await makeBackgroundTestFiles(store:store,root:root.appendingPathComponent("background"),protection:writer)
        let original=try await files.importOriginal(source:source,id:.init(),displayName:.init("original.bin"),contentType:.init("application/octet-stream"),purpose:.personalAvatar,maximumBytes:4,maximumSelections:1)
        let sourceUse=try await files.borrowSelection(original.id)
        let coordinator=try BackgroundTransferCoordinator(sessionID:sessionID,activationID:UUID(),store:store,scheduler:scheduler,driver:driver,files:files,root:root.appendingPathComponent("background"),protectionWriter:writer)
        let recovery = expiresWithoutCallback ? Task { try await coordinator.run() } : nil
        try await coordinator.initialize()
        if expiresWithoutCallback {
            await driver.waitForInitialActivityScan()
            try await coordinator.cancel(jobID: UUID()) // Join the initial reconciliation before enqueue.
        }
        try await coordinator.enqueue(job:job,resourceOwner:owner,plan:plan,source:sourceUse)
        #expect(await driver.resumedAfterMapping)
        let copiedFile=try #require(await driver.copiedFile)
        #expect(writer.policy(at:copiedFile) == .untilFirstAuthentication)
        #expect(writer.policy(at:source) == nil)
        #expect(writer.policy(at:sourceUse.fileURL) == .complete)
        #expect(try await store.resourceTransfer(id:id)?.nextAction == .awaitingBackground)
        #expect(try await store.dueResourceTransfers().isEmpty)
        #expect(await scheduler.snapshot().active==1)
        if !expiresWithoutCallback {
            await driver.setSentBytes(2)
            let live = await coordinator.transferProgress()[.upload(id)]
            #expect(live?.transferredBytes == 2 && live?.expectedBytes == 4)
            #expect(live?.attemptID == (await driver.tasks()).first?.mappingID)
            #expect(try await store.resourceTransfer(id: id)?.nextAction == .awaitingBackground)
        }
        if expiresWithoutCallback {
            // The driver emits no callbacks. Only enqueue's wake can install
            // the grant timer and drain this actual task at expiry.
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    while !(await driver.tasks()).isEmpty { try Task.checkCancellation(); await Task.yield() }
                }
                group.addTask { try await Task.sleep(for: .seconds(5)); throw URLError(.timedOut) }
                defer { group.cancelAll() }; _ = try await group.next()
            }
        }
        if userPause { try await store.requestManagedUploadPause(id) }
        else { _ = try await store.requestResourceCancellation(id:id) }
        if pauseDrain {
            let cancellation=Task { try await coordinator.cancel(jobID:id) }
            await driver.waitForDrain()
            #expect(FileManager.default.fileExists(atPath:copiedFile.path))
            #expect(try await files.snapshot().backgroundReservedBytes>0)
            #expect(await scheduler.snapshot().active==1)
            if userPause {
                let row = try #require(try await store.managedResourceTransfers(.init()).entries.first)
                #expect(row.phase == .pausing && !row.actions.contains(.resume))
                await #expect(throws: ResourceTransferManagementError.actionUnavailable) { try await store.resumeManagedResourceTransfer(.upload(id)) }
            }
            await driver.finishDrain()
            try await cancellation.value
        } else { try await coordinator.cancel(jobID:id) }
        let cancelled=try #require(await store.resourceTransfer(id:id))
        #expect(await coordinator.transferProgress().isEmpty)
        if userPause {
            #expect(!cancelled.cancellationRequested && cancelled.control == .pause && cancelled.nextAction == .status)
            #expect(try await store.dueResourceTransfers(now: .distantFuture).isEmpty)
            let row = try #require(try await store.managedResourceTransfers(.init(group: .attention)).entries.first)
            #expect(row.phase == .paused && row.actions == [.resume, .cancelUnbound])
            try await store.resumeManagedResourceTransfer(.upload(id))
            #expect(try await store.resourceTransfer(id: id)?.control == .run)
            #expect(try await store.resourceTransfer(id: id)?.session?.locator == session.locator)
        } else { #expect(cancelled.cancellationRequested && cancelled.nextAction == .cancel) }
        #expect(cancelled.request.operationID==request.operationID)
        #expect(await scheduler.snapshot().active==0)
        #expect(!FileManager.default.fileExists(atPath:copiedFile.path))
        #expect(try await files.snapshot().backgroundReservedBytes==0)
        #expect(try Data(contentsOf:source)==Data([1,2,3,4]))
        await coordinator.close()
        recovery?.cancel(); _ = await recovery?.result
        await sourceUse.release();await files.close();try await store.close()
    }
    @Test func failedProtectionWriteLeavesNoReceiptToMistakeForProtectedHandoff() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let inbox=try BackgroundResultInbox(root:root,sessionID:UUID(),protectionWriter:RejectResultProtection())
        #expect(throws:BackgroundTransferError.protectedDataUnavailable) {
            try inbox.write(.init(mappingID:UUID(),taskIdentifier:1,statusCode:200,errorCode:nil,sentBytes:1))
        }
        #expect(try inbox.results().isEmpty)
    }
    @Test func opaqueInboxIsBoundedAndContainsNoEndpointMaterial() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let inbox=try BackgroundResultInbox(root:root,sessionID:UUID())
        let id=UUID(),result=BackgroundTransferResult(mappingID:id,taskIdentifier:9,statusCode:200,errorCode:nil,sentBytes:32,originDigest:BackgroundResultInbox.originDigest(URL(string:"https://provider.example/path?secret=token")))
        try inbox.write(result)
        #expect(try inbox.results()==[result])
        let data=try Data(contentsOf:inbox.directory.appendingPathComponent(id.uuidString+".result"))
        let text=String(decoding:data,as:UTF8.self)
        #expect(!text.contains("provider.example"));#expect(!text.contains("token"));#expect(data.count<2048)
        try inbox.remove(id);#expect(try inbox.results().isEmpty)
        #expect(BackgroundResultInbox.originDigest(URL(string:"http://provider.example"))==nil)
    }
}
private actor BackgroundDriver:BackgroundSessionDriving,BackgroundProtectedDataChecking {
    private var available=true
    private var wake:@Sendable () async -> Void = {}
    private var actual:[BackgroundSystemTask]
    private var drains: [CheckedContinuation<Void,Never>] = []
    private var drainFinished = false
    private(set) var entered=false
    private(set) var protectionChecks = 0
    private(set) var wakeInstalled=false
    init(tasks:[BackgroundSystemTask]) { actual=tasks }
    func tasks() -> [BackgroundSystemTask] { actual }
    func create(request:URLRequest,file:URL,mappingID:UUID) throws -> Int { throw BackgroundTransferError.unsupported }
    func resume(_ identifier:Int) {}
    func installWake(_ wake:@escaping @Sendable () async -> Void) { wakeInstalled=true;self.wake=wake }
    func protectedDataAvailable() -> Bool { protectionChecks += 1; return available }
    func setProtection(_ available:Bool) async { self.available=available;await wake() }
    func completeSystemTask(_ id:Int) async { actual.removeAll {$0.identifier==id};await wake() }
    func cancelAndDrain(_ identifiers:[Int]) async {
        guard actual.contains(where: { identifiers.contains($0.identifier) }) else { return }
        entered=true
        if !drainFinished { await withCheckedContinuation { drains.append($0) } }
        actual.removeAll { identifiers.contains($0.identifier) }
    }
    func waitForDrain() async { while !entered { await Task.yield() } }
    func finishDrain() {
        drainFinished = true
        let pending = drains; drains.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor BackgroundEnqueueDriver:BackgroundSessionDriving {
    func setSentBytes(_ bytes: Int64) {
        actual = actual.map { .init(identifier: $0.identifier, mappingID: $0.mappingID, suspended: $0.suspended, sentBytes: bytes) }
    }
    private let store:GRDBLocalSyncStore
    private let sessionID:UUID
    private let pauseDrain:Bool
    private var enteredDrain=false
    private var drains: [CheckedContinuation<Void,Never>] = []
    private var drainFinished = false
    private var actual:[BackgroundSystemTask]=[]
    private(set) var resumedAfterMapping=false
    private(set) var copiedFile:URL?
    init(store:GRDBLocalSyncStore,sessionID:UUID,pauseDrain:Bool=false) { self.store=store;self.sessionID=sessionID;self.pauseDrain=pauseDrain }
    private var scans = 0
    func tasks() -> [BackgroundSystemTask] { scans += 1; return actual }
    func waitForInitialActivityScan() async { while scans < 2 { await Task.yield() } }
    func create(request:URLRequest,file:URL,mappingID:UUID) throws -> Int {
        #expect(request.value(forHTTPHeaderField:"Authorization")==nil)
        #expect(try Data(contentsOf:file)==Data([1,2,3,4]))
        copiedFile=file
        actual=[.init(identifier:10,mappingID:mappingID,suspended:true)];return 10
    }
    func resume(_ identifier:Int) async throws {
        let mappings=try await store.activeBackgroundMappings(session:sessionID)
        resumedAfterMapping=mappings.contains {$0.taskIdentifier==identifier}
        guard resumedAfterMapping else { throw BackgroundTransferError.mappingConflict }
        actual=actual.map { .init(identifier:$0.identifier,mappingID:$0.mappingID,suspended:false) }
    }
    func cancelAndDrain(_ identifiers:[Int]) async {
        guard actual.contains(where: { identifiers.contains($0.identifier) }) else { return }
        if pauseDrain && !drainFinished {
            enteredDrain=true
            // Native URLSession completes every concurrent cancel/drain caller.
            // A single continuation can be overwritten by reconciliation/close.
            await withCheckedContinuation { drains.append($0) }
        }
        actual.removeAll { identifiers.contains($0.identifier) }
    }
    func waitForDrain() async { while !enteredDrain { await Task.yield() } }
    func finishDrain() {
        drainFinished = true
        let pending = drains; drains.removeAll()
        for waiter in pending { waiter.resume() }
    }
    func installWake(_ wake:@escaping @Sendable () async -> Void) {}
}

private final class BackgroundProtectionRecorder:ResourceFileProtectionWriting {
    private let values=Mutex<[String:ResourceFileProtection]>([:])
    func apply(_ protection:ResourceFileProtection,to file:URL) { values.withLock { $0[file.path]=protection } }
    func policy(at file:URL) -> ResourceFileProtection? { values.withLock { $0[file.path] } }
}

private struct RejectResultProtection:ResourceFileProtectionWriting {
    func apply(_ protection:ResourceFileProtection,to file:URL) throws {
        if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            throw BackgroundTransferError.protectedDataUnavailable
        }
    }
}

private func makeBackgroundTestFiles(store: GRDBLocalSyncStore, root: URL,
    protection: any ResourceFileProtectionWriting = SystemResourceFileProtectionWriter()) async throws -> ResourceFileStore {
    try .init(root: root.appending(path: "protected-resources"), backgroundRoot: root,
        journal: await store.resourceFileJournal(), protection: protection)
}
