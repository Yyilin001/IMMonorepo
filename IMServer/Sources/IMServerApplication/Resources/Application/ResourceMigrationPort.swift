import Foundation

/// Trusted maintenance input, never an end-user upload or a change of logical home.
public struct ResourceMigrationRequest: Equatable, Codable, Sendable {
    public let operationID: UUID
    public let mediaID: UUID
    public let generation: Int64
    public let variantID: UUID?
    public let targetBinding: StorageBinding
    public init(operationID: UUID, mediaID: UUID, generation: Int64, variantID: UUID? = nil, targetBinding: StorageBinding) throws {
        guard generation > 0 else { throw ResourceProviderError.preconditionFailed }
        self.operationID=operationID; self.mediaID=mediaID; self.generation=generation
        self.variantID=variantID; self.targetBinding=targetBinding
    }
}

public struct ResourceMigrationStatus: Sendable {
    public enum State: String, Decodable, Sendable { case pending, copying, switched }
    public let request: ResourceMigrationRequest
    public let state: State
    public let source: StoredObjectFacts
    public let destination: StoredObjectFacts
    package init(request: ResourceMigrationRequest, state: State, source: StoredObjectFacts,
                 destination: StoredObjectFacts) {
        self.request = request; self.state = state; self.source = source; self.destination = destination
    }
}

public struct ResourceMigrationClaim: Sendable {
    public let status: ResourceMigrationStatus
    public let token: UUID
    package init(status: ResourceMigrationStatus, token: UUID) { self.status = status; self.token = token }
}

public protocol ResourceMigrationPort: Sendable {
    func prepare(_ request: ResourceMigrationRequest, maximumBytes: Int64,
                 allocate: @escaping @Sendable (StoredObjectFacts) throws -> StoredObjectReference) async throws -> ResourceMigrationStatus
    func status(_ operationID: UUID) async throws -> ResourceMigrationStatus
    func claim(_ operationID: UUID) async throws -> ResourceMigrationClaim?
    func publish(_ claim: ResourceMigrationClaim, observed: StoredObjectFacts) async throws
    func retry(_ claim: ResourceMigrationClaim) async throws
    func recoverable(limit: Int) async throws -> [UUID]
}
