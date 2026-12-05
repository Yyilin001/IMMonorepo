import Foundation
import IMCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum BackgroundTransferError: Error, Equatable, Sendable {
    case unsupported, invalidAuthorization, closed, capacityExceeded, protectedDataUnavailable, mappingConflict
}
public struct BackgroundSystemTask: Sendable, Equatable {
    public let identifier: Int
    public let mappingID: UUID?
    public let suspended: Bool
    public let sentBytes: Int64?
    public let receivedBytes: Int64?
    public init(identifier:Int,mappingID:UUID?,suspended:Bool=false,sentBytes:Int64?=nil,receivedBytes:Int64?=nil) {
        self.identifier=identifier;self.mappingID=mappingID;self.suspended=suspended
        self.sentBytes=sentBytes;self.receivedBytes=receivedBytes
    }
}
/// A durable inbox entry contains no request, URL, credential, headers or response body.
public struct BackgroundTransferResult: Codable, Sendable, Equatable {
    public let mappingID: UUID
    public let taskIdentifier: Int
    public let statusCode: Int?
    public let errorCode: Int?
    public let sentBytes: Int64
    public let receivedBytes: Int64?
    public let originDigest: String?
    public let retryNotBefore: Date?
    public init(mappingID:UUID,taskIdentifier:Int,statusCode:Int?,errorCode:Int?,sentBytes:Int64,
                originDigest:String?=nil,retryNotBefore:Date?=nil,receivedBytes:Int64?=nil) {
        self.mappingID=mappingID;self.taskIdentifier=taskIdentifier;self.statusCode=statusCode;self.errorCode=errorCode
        self.receivedBytes=receivedBytes;self.sentBytes=sentBytes;self.originDigest=originDigest;self.retryNotBefore=retryNotBefore
    }
}
public protocol BackgroundTaskSessionDriving: Sendable {
    func invalidateAfterDrain()
    func tasks() async -> [BackgroundSystemTask]
    func resume(_ identifier: Int) async throws
    /// Returns only after the real system task completion callback.
    func cancelAndDrain(_ identifiers: [Int]) async
    func installWake(_ wake: @escaping @Sendable () async -> Void) async
}
public protocol BackgroundSessionDriving: BackgroundTaskSessionDriving {
    func create(request: URLRequest, file: URL, mappingID: UUID) async throws -> Int
}
public protocol BackgroundDownloadSessionDriving: BackgroundTaskSessionDriving {
    /// Only an explicit provider delegation permits the OS to persist this request.
    /// The driver must enforce `target.networkConstraints` or reject the task.
    func create(target: ClientMediaTransferTarget, mappingID: UUID) async throws -> Int
}
public struct BackgroundTaskMapping: Sendable, Equatable {
    public let id:UUID,sessionID:UUID,jobID:UUID,activationID:UUID,sourceToken:UUID
    public let taskIdentifier:Int
    public let partNumber:Int?
    public let expectedBytes:Int64
    public let expiresAt:Date
    public let originDigest:String
}

public protocol BackgroundProtectedDataChecking:Sendable {
    func protectedDataAvailable() async -> Bool
}

public extension BackgroundTaskSessionDriving {
    func invalidateAfterDrain() {}
}
