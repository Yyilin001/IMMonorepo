import IMClientRuntime
import IMClientNetwork
import IMClientPlatform
import IMCore
import Foundation
#if os(iOS)
import UIKit

/// URLSession owns the OS task. Its serial delegate queue persists only opaque results;
/// protected business SQLite is never a prerequisite for the system completion handler.
public final class NativeBackgroundSession: NSObject, BackgroundSessionDriving, BackgroundDownloadSessionDriving, BackgroundProtectedDataChecking, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var wake: @Sendable () async -> Void = {}
        var completed: Set<Int> = []
        var drains: [Int:[CheckedContinuation<Void,Never>]] = [:]
        var responseBytes: [Int:Int] = [:]
        var downloadErrors: [Int:Int] = [:]
    }
    private let state=Lock(initialState: State())
    private let inbox:BackgroundResultInbox
    private let isDownload: Bool
    private let root: URL
    private let locator: BackgroundSessionDirectory?
    private let sessionID: UUID
    let eventOwnerID = UUID()
    public let identifier:String
    private var session:URLSession!
    private var protectedDataObserver:(any NSObjectProtocol)?
    private static let registry=Lock<[String:NativeBackgroundSession]>(initialState: [:])
    public static func shared(sessionID:UUID,root:URL) throws -> NativeBackgroundSession {
        try shared(sessionID: sessionID, root: root, locator: .production())
    }
    public static func sharedDownload(sessionID: UUID, root: URL) throws -> NativeBackgroundSession {
        try sharedDownload(sessionID: sessionID, root: root, locator: .production())
    }
    static func shared(sessionID: UUID, root: URL, locator: BackgroundSessionDirectory) throws -> NativeBackgroundSession {
        try shared(sessionID: sessionID, root: root, download: false, locator: locator)
    }
    static func sharedDownload(sessionID: UUID, root: URL, locator: BackgroundSessionDirectory) throws -> NativeBackgroundSession {
        try shared(sessionID: sessionID, root: root, download: true, locator: locator)
    }
    static func existing(identifier: String) -> NativeBackgroundSession? { registry.withLock { $0[identifier] } }
    static func quarantine(sessionID: UUID, root: URL, download: Bool) throws -> NativeBackgroundSession {
        try shared(sessionID: sessionID, root: root, download: download, locator: nil)
    }
    private static func shared(sessionID: UUID, root: URL, download: Bool, locator: BackgroundSessionDirectory?) throws -> NativeBackgroundSession {
        let name = (download ? "im.background.download." : "im.background.") + sessionID.uuidString.lowercased()
        return try registry.withLock { values in
            if let existing=values[name] {
                guard existing.root.path == root.standardizedFileURL.path else { throw BackgroundTransferError.mappingConflict }
                if let locator { try locator.register(session: sessionID, kind: download ? .download : .upload, root: root) }
                return existing
            }
            guard values.count<16 else { throw BackgroundTransferError.capacityExceeded }
            let value=try NativeBackgroundSession(sessionID:sessionID,root:root,download:download,locator:locator);values[name]=value;return value
        }
    }
    private init(sessionID:UUID,root:URL,download:Bool,locator:BackgroundSessionDirectory?) throws {
        isDownload = download
        self.sessionID = sessionID
        self.root = root.standardizedFileURL; self.locator = locator
        identifier = (download ? "im.background.download." : "im.background.") + sessionID.uuidString.lowercased()
        inbox = try .init(root: download ? root.appendingPathComponent("downloads", isDirectory: true) : root, sessionID: sessionID)
        try locator?.register(session: sessionID, kind: download ? .download : .upload, root: root)
        super.init()
        protectedDataObserver=NotificationCenter.default.addObserver(forName:UIApplication.protectedDataDidBecomeAvailableNotification,object:nil,queue:nil) { [weak self] _ in
            guard let self else { return }
            let wake=self.state.withLock { $0.wake }
            Task { await wake() }
        }
        let configuration=URLSessionConfiguration.background(withIdentifier:identifier)
        configuration.httpCookieStorage=nil;configuration.httpShouldSetCookies=false;configuration.urlCache=nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest=30;configuration.timeoutIntervalForResource=900
        configuration.httpMaximumConnectionsPerHost=2;configuration.isDiscretionary=false
        configuration.sessionSendsLaunchEvents=true;configuration.waitsForConnectivity=true
        let queue=OperationQueue();queue.maxConcurrentOperationCount=1;queue.name="IM.BackgroundTransferDelegate"
        session=URLSession(configuration:configuration,delegate:self,delegateQueue:queue)
    }
    public func installWake(_ wake:@escaping @Sendable () async -> Void) async { state.withLock { $0.wake=wake } }
    private func rawTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in session.getAllTasks { continuation.resume(returning:$0) } }
    }
    public func tasks() async -> [BackgroundSystemTask] {
        await rawTasks().map { .init(identifier:$0.taskIdentifier,mappingID:$0.taskDescription.flatMap(UUID.init(uuidString:)),suspended:$0.state == .suspended,
            sentBytes: $0.countOfBytesSent, receivedBytes: $0.countOfBytesReceived) }
    }
    public func create(request:URLRequest,file:URL,mappingID:UUID) async throws -> Int {
        try Task.checkCancellation()
        guard !isDownload, locator != nil else { throw BackgroundTransferError.unsupported }
        let task=session.uploadTask(with:request,fromFile:file)
        task.taskDescription=mappingID.uuidString
        return task.taskIdentifier
    }
    public func create(target: ClientMediaTransferTarget, mappingID: UUID) async throws -> Int {
        try Task.checkCancellation()
        guard isDownload, locator != nil else { throw BackgroundTransferError.unsupported }
        let permit = try ResourceBackgroundDownloadInbox(root: root, sessionID: sessionID).permit(mappingID)
        guard permit.state == .prepared, permit.grant == target.backgroundDownloadAuthorization,
              permit.originDigest == BackgroundResultInbox.originDigest(target.url) else { throw BackgroundTransferError.mappingConflict }
        let task = session.downloadTask(with: try BackgroundDownloadRequest.make(target: target))
        task.taskDescription = mappingID.uuidString
        return task.taskIdentifier
    }
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard isDownload, locator != nil, let mappingID = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else {
            downloadTask.cancel(); return
        }
        do {
            guard let response = downloadTask.response as? HTTPURLResponse,
                  response.statusCode == 200 || response.statusCode == 206 else { return }
            try ResourceBackgroundDownloadInbox(root: root, sessionID: sessionID).receive(location,
                mapping: mappingID, identifier: downloadTask.taskIdentifier,
                origin: BackgroundResultInbox.originDigest(response.url), status: response.statusCode,
                contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                contentEncoding: response.value(forHTTPHeaderField: "Content-Encoding"),
                contentLength: response.expectedContentLength < 0 ? nil : response.expectedContentLength)
        } catch {
            state.withLock { $0.downloadErrors[downloadTask.taskIdentifier] = URLError.cannotWriteToFile.rawValue }
        }
    }
    public func resume(_ identifier:Int) async throws {
        try Task.checkCancellation()
        guard let task=await rawTasks().first(where:{$0.taskIdentifier==identifier}) else { throw BackgroundTransferError.mappingConflict }
        task.resume()
    }
    public func cancelAndDrain(_ identifiers:[Int]) async {
        let targets=await rawTasks().filter { identifiers.contains($0.taskIdentifier) }
        await withTaskGroup(of:Void.self) { group in
            for target in targets {
                group.addTask {
                    await withCheckedContinuation { continuation in
                        let complete=self.state.withLock { value in
                            if value.completed.contains(target.taskIdentifier) { return true }
                            value.drains[target.taskIdentifier,default:[]].append(continuation);return false
                        }
                        if complete { continuation.resume() }
                        else { target.cancel() }
                    }
                }
            }
            await group.waitForAll()
        }
    }
    public func invalidateAfterDrain() {
        if let observer=protectedDataObserver { NotificationCenter.default.removeObserver(observer);protectedDataObserver=nil }
        session.invalidateAndCancel()
        let owned = Self.registry.withLock { values in
            guard values[identifier] === self else { return false }
            try? locator?.unregister(session:sessionID,kind:isDownload ? .download : .upload,root:root)
            values[identifier]=nil
            return true
        }
        // Logout may invalidate the session before Foundation delivers its final
        // events callback. Actual tasks have already drained; never strand UIKit.
        if owned { Task { @MainActor in BackgroundTransferEvents.finished(identifier:self.identifier,owner:self.eventOwnerID) } }
    }
    public func protectedDataAvailable() async -> Bool {
        await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
    }
    public func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        let tooLarge=state.withLock { value in
            let count=value.responseBytes[dataTask.taskIdentifier,default:0]
            guard data.count<=65_536-count else { return true }
            value.responseBytes[dataTask.taskIdentifier]=count+data.count;return false
        }
        if tooLarge { dataTask.cancel() }
    }
    public func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:(any Error)?) {
        let response=task.response as? HTTPURLResponse
        let downloadError = state.withLock { $0.downloadErrors.removeValue(forKey: task.taskIdentifier) }
        if locator != nil, let mappingID=task.taskDescription.flatMap(UUID.init(uuidString:)) {
            let result=BackgroundTransferResult(mappingID:mappingID,taskIdentifier:task.taskIdentifier,
                statusCode:response?.statusCode,errorCode:(error as NSError?)?.code ?? downloadError,sentBytes:task.countOfBytesSent,
                originDigest:BackgroundResultInbox.originDigest(response?.url),
                retryNotBefore:RetryAfter.date(from:response?.value(forHTTPHeaderField:"Retry-After")),
                receivedBytes:task.countOfBytesReceived)
            // If first-unlock protection prevents this write, the Complete business mapping
            // remains. Missing system tasks reconcile the original job after unlock.
            try? inbox.write(result)
            // Upload sources belong to the account FileStore. This callback
            // records completion only; it cannot bypass the durable capacity
            // record or race the coordinator's actual-task drain.
        }
        let callbacks=state.withLock { value -> ([CheckedContinuation<Void,Never>],@Sendable () async -> Void) in
            value.completed.insert(task.taskIdentifier)
            if value.completed.count>128 { value.completed=Set(value.completed.sorted().suffix(128)) }
            value.responseBytes[task.taskIdentifier]=nil
            return (value.drains.removeValue(forKey:task.taskIdentifier) ?? [],value.wake)
        }
        for callback in callbacks.0 { callback.resume() }
        Task { await callbacks.1() }
    }
    public func urlSessionDidFinishEvents(forBackgroundURLSession session:URLSession) {
        // Every preceding completion persisted its inbox synchronously on this serial queue.
        Task { @MainActor in BackgroundTransferEvents.finished(identifier:self.identifier,owner:self.eventOwnerID) }
    }
    // Background sessions do not call redirect rejection delegates. Only native redirect-free
    // provider grants are eligible, and result origin is independently checked before reconciliation.
}

@MainActor
public enum BackgroundTransferEvents {
    private struct Handler { let completion: () -> Void; var owner: UUID? }
    private static var handlers:[String:Handler]=[:]
    private static var drains:[String:(owner:UUID,task:Task<Void,Never>)]=[:]
    public static func handle(identifier:String,completion:@escaping () -> Void) {
        do {
            handle(identifier:identifier,directory:try .production(),
                orphanRoot:try BackgroundTransferCoordinator.defaultRoot().appending(path:"orphan-sessions"),completion:completion)
        } catch { completion() }
    }
    static func handle(identifier:String,directory:BackgroundSessionDirectory,orphanRoot:URL,completion:@escaping () -> Void) {
        let download = identifier.hasPrefix("im.background.download.")
        let prefix = download ? "im.background.download." : "im.background."
        guard identifier.hasPrefix(prefix),let id=UUID(uuidString:String(identifier.dropFirst(prefix.count))) else { completion();return }
        guard handlers.count<16 || handlers[identifier] != nil else { completion();return }
        if let previous=handlers.updateValue(.init(completion:completion,owner:nil),forKey:identifier) { previous.completion() }
        if let existing=NativeBackgroundSession.existing(identifier:identifier) {
            handlers[identifier]?.owner=existing.eventOwnerID
            return
        }
        do {
            let root=try directory.resolve(session:id,kind:download ? .download : .upload)
            let driver:NativeBackgroundSession
            if download { driver = try NativeBackgroundSession.sharedDownload(sessionID:id,root:root,locator:directory) }
            else { driver = try NativeBackgroundSession.shared(sessionID:id,root:root,locator:directory) }
            handlers[identifier]?.owner=driver.eventOwnerID
        } catch {
            // No valid account route: attach only to cancel/drain actual OS
            // work. The quarantine session cannot create tasks or keep bytes,
            // and never recreates a retired account directory.
            do {
                let root=orphanRoot.appending(path:id.uuidString)
                let driver=try NativeBackgroundSession.quarantine(sessionID:id,root:root,download:download)
                handlers[identifier]?.owner=driver.eventOwnerID
                if drains[identifier] == nil {
                    let work=Task {
                        await driver.cancelAndDrain(await driver.tasks().map(\.identifier))
                        driver.invalidateAfterDrain()
                        try? FileManager.default.removeItem(at:root)
                        if drains[identifier]?.owner == driver.eventOwnerID { drains[identifier]=nil }
                    }
                    drains[identifier]=(driver.eventOwnerID,work)
                }
            } catch { handlers.removeValue(forKey:identifier)?.completion() }
        }
    }
    static func finished(identifier:String,owner:UUID) {
        guard handlers[identifier]?.owner == owner else { return }
        handlers.removeValue(forKey:identifier)?.completion()
    }
}
#endif
