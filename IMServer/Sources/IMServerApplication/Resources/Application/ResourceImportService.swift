import Foundation
import IMCore

public struct ResourceImportSnapshot: Sendable {
    public let request: ResourceImportRequest
    public let session: ResourceUploadSession?
    public let state: ResourceImportState
    public init(request: ResourceImportRequest, session: ResourceUploadSession?, state: ResourceImportState) {
        self.request = request; self.session = session; self.state = state
    }
}

public struct ResourceImportSourceGrant: Sendable {
    public let contentType: String
    public let facts: StoredObjectFacts
    public let displayName: ResourceDisplayName
    public let duration: Int64?
    public let previews: [Int: StoredObjectFacts]
    public let recheck: @Sendable () async throws -> Void
    public init(contentType: String, facts: StoredObjectFacts, displayName: ResourceDisplayName,
                duration: Int64? = nil, previews: [Int: StoredObjectFacts] = [:], recheck: @escaping @Sendable () async throws -> Void) {
        self.duration = duration
        self.previews = previews
        self.contentType = contentType; self.facts = facts; self.displayName = displayName; self.recheck = recheck
    }
}

public struct ResourceImportRecoveryItem: Sendable {
    public let ownerID: String
    public let request: ResourceImportRequest
    public let locator: ResourceImportLocator
    public let actor: UserID
    public let device: DeviceID
    public init(ownerID: String, request: ResourceImportRequest, locator: ResourceImportLocator, actor: UserID, device: DeviceID) {
        self.ownerID = ownerID; self.request = request; self.locator = locator; self.actor = actor; self.device = device
    }
}

public protocol ResourceImportPort: Sendable {
    func create(_ request: ResourceImportRequest, actor: UserID, device: DeviceID) async throws
    func snapshot(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws -> ResourceImportSnapshot
    func cancellationSnapshot(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws -> ResourceImportSnapshot
    func acquireSource(_ request: ResourceImportRequest, actor: UserID, device: DeviceID) async throws -> ResourceImportSourceGrant
    func attach(_ session: ResourceUploadSession, locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws
    func mark(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID, state: ResourceImportState) async throws
    func releaseSource(_ request: ResourceImportRequest, actor: UserID) async throws
    func recoveryCandidates(ownerID: String, limit: Int) async throws -> [ResourceImportRecoveryItem]
    /// Worker-only reconciliation of durable target closure; never grants client access or copies bytes.
    func reconcileTargetClosure(_ item: ResourceImportRecoveryItem) async throws -> Bool
    func recordRecoveryFailure(_ item: ResourceImportRecoveryItem) async throws -> Bool
}

/// Copies exact held source bytes. The source hold is released only after target closure.
public struct ResourceImportService: Sendable {
    let resources: ResourceService
    let resolve: ResourceStoreResolving
    let persistence: any ResourceImportPort
    let registry: ResourceStorageRegistry
    let transports: [StorageBinding: any UploadTransport]

    public init(resources: ResourceService, resolve: @escaping ResourceStoreResolving,
                persistence: any ResourceImportPort, registry: ResourceStorageRegistry,
                transports: [any UploadTransport]) {
        self.resources = resources; self.resolve = resolve; self.persistence = persistence; self.registry = registry
        self.transports = Dictionary(uniqueKeysWithValues: transports.map { ($0.binding, $0) })
    }

    public func create(_ request: ResourceImportRequest, actor: UserID, device: DeviceID) async throws -> ResourceImportStatus {
        // Avatar crops require explicit client preparation and two exact renditions.
        guard case .messageAttachment = request.targetUsage else { throw ResourceProviderError.unsupportedCapability }
        try await persistence.create(request, actor: actor, device: device)
        let locator = ResourceImportLocator(home: request.targetUsage.home(actorUserID: actor), operationID: request.operationID)
        return try await resume(locator, actor: actor, device: device)
    }

    public func resume(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws -> ResourceImportStatus {
        let snapshot = try await persistence.snapshot(locator, actor: actor, device: device)
        let request = snapshot.request
        if snapshot.state == .cancelled || snapshot.state == .failed { return try outcome(snapshot, locator: locator) }
        if let session = snapshot.session {
            let current = try await resources.status(session.locator, actor: actor, device: device)
            if current.state == .completed {
                let state = Self.importState(current)
                try await persistence.mark(locator, actor: actor, device: device, state: state)
                try await persistence.releaseSource(request, actor: actor)
                return try .init(locator: locator, mediaID: request.targetMediaID, state: state,
                    bindableUntil: state == .ready ? current.bindableUntil : nil)
            }
            if [.cancelled, .expired, .failed].contains(current.state) {
                try await persistence.mark(locator, actor: actor, device: device, state: .failed)
                try await persistence.releaseSource(request, actor: actor)
                return try .init(locator: locator, mediaID: request.targetMediaID, state: .failed, bindableUntil: nil)
            }
        }
        let source = try await persistence.acquireSource(request, actor: actor, device: device)
        try await source.recheck()
        let upload = try ResourceUploadRequest(operationID: .init(request.operationID.rawValue),
            mediaID: request.targetMediaID, usage: request.targetUsage, contentType: source.contentType,
            byteCount: source.facts.byteCount,
            checksum: .init(sha256WireBytes: source.facts.sha256), clientModes: [.httpPut], displayName: source.displayName,
            clientDurationMilliseconds: source.duration)
        let session = try await resources.create(upload, actor: actor, device: device)
        try await persistence.attach(session, locator: locator, actor: actor, device: device)
        let store = try await resolve(locator.home, request.targetUsage, actor, device)
        let target = try await store.upload(session: try session.locator.sessionID.requireUUID(), actor: try actor.requireUUID(), device: try device.requireUUID())
        guard let transport = transports[target.placement.binding] else { throw ResourceProviderError.configurationInvalid }
        if !source.previews.isEmpty {
            guard Set(source.previews.keys).isSubset(of: [320, 1280]), let reservations = store as? any ResourcePreviewReserving
            else { throw ResourceProviderError.integrityMismatch }
            let refs = try await reservations.reservePreviews(for: target, actor: actor.requireUUID(),
                device: device.requireUUID(), allocate: resources.allocate)
            var copies: [Int: StoredObjectFacts] = [:]
            for (size, facts) in source.previews {
                guard let destination = refs[size], destination != target.placement else { throw ResourceProviderError.integrityMismatch }
                copies[size] = try await registry.copyVerified(facts, to: destination)
            }
            try await reservations.publishImportedPreviews(copies, for: target, actor: actor.requireUUID(), device: device.requireUUID())
        }
        let origin = try registry.storage(for: source.facts.reference.binding)
        if source.facts.reference.binding == target.placement.binding, origin is any NativeObjectCopying {
            _ = try await registry.copyVerified(source.facts, to: target.placement)
        } else {
            let bytes = try await origin.read(source.facts.reference)
            try await transport.importBytes(mediaID: request.targetMediaID, contentType: source.contentType,
                byteCount: source.facts.byteCount, bytes: bytes)
        }
        try await source.recheck()
        let completed = try await resources.finalize(.init(locator: session.locator, generation: session.generation), actor: actor, device: device, importedManifest: source.facts.blockManifest)
        let state = Self.importState(completed)
        try await persistence.mark(locator, actor: actor, device: device, state: state)
        try await persistence.releaseSource(request, actor: actor)
        return try .init(locator: locator, mediaID: request.targetMediaID,
            state: state, bindableUntil: state == .ready ? completed.bindableUntil : nil)
    }

    public func status(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws -> ResourceImportStatus {
        let snapshot = try await persistence.snapshot(locator, actor: actor, device: device)
        guard let session = snapshot.session, snapshot.state != .cancelled, snapshot.state != .failed else {
            return try outcome(snapshot, locator: locator)
        }
        let current = try await resources.status(session.locator, actor: actor, device: device)
        let state = Self.importState(current)
        return try .init(locator: locator, mediaID: snapshot.request.targetMediaID,
            state: state, bindableUntil: state == .ready ? current.bindableUntil : nil)
    }

    public func cancel(_ locator: ResourceImportLocator, actor: UserID, device: DeviceID) async throws -> ResourceImportStatus {
        let snapshot = try await persistence.cancellationSnapshot(locator, actor: actor, device: device)
        if let session = snapshot.session {
            _ = try await resources.cancel(.init(locator: session.locator, generation: session.generation), actor: actor, device: device)
        }
        try await persistence.mark(locator, actor: actor, device: device, state: .cancelled)
        try await persistence.releaseSource(snapshot.request, actor: actor)
        return try .init(locator: locator, mediaID: snapshot.request.targetMediaID, state: .cancelled, bindableUntil: nil)
    }

    @discardableResult
    public func runOnce(ownerID: String, limit: Int = 16) async throws -> Int {
        let candidates = try await persistence.recoveryCandidates(ownerID: ownerID, limit: limit)
        for item in candidates {
            try Task.checkCancellation()
            do {
                if try await persistence.reconcileTargetClosure(item) {
                    try await persistence.releaseSource(item.request, actor: item.actor)
                } else {
                    _ = try await resume(item.locator, actor: item.actor, device: item.device)
                }
            }
            catch {
                if try await persistence.recordRecoveryFailure(item) {
                    try await persistence.releaseSource(item.request, actor: item.actor)
                }
            }
        }
        return candidates.count
    }

    private static func importState(_ session: ResourceUploadSession) -> ResourceImportState {
        if [.cancelled, .expired, .failed].contains(session.state)
            || [.rejected, .deletionPending].contains(session.resourceState) { return .failed }
        return session.resourceState == .ready ? .ready : .processing
    }

    private func outcome(_ snapshot: ResourceImportSnapshot, locator: ResourceImportLocator) throws -> ResourceImportStatus {
        try .init(locator: locator, mediaID: snapshot.request.targetMediaID, state: snapshot.state, bindableUntil: nil)
    }
}
