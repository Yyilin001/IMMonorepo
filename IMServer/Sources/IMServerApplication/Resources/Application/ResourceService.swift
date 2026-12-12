import IMServerContracts
import Foundation
import IMCore

/// Persistent lifecycle orchestration. Storage work never occurs inside a database transaction.
public struct ResourceService: Sendable {
    private let resolve: ResourceStoreResolving
    private let registry: ResourceStorageRegistry
    private let transports: [StorageBinding: any UploadTransport]
    let allocate: @Sendable (StorageBinding) throws -> StoredObjectReference
    private let maximumBytes: Int64
    private let maximumImageBytes: Int64?
    private let supportsAvatars: Bool
    private let onUploadPublished: (@Sendable () -> Void)?
    public init(resolve: @escaping ResourceStoreResolving, registry: ResourceStorageRegistry,
                transports: [any UploadTransport], maximumBytes: Int64, supportsAvatars: Bool = false,
                maximumImageBytes: Int64? = nil,
                onUploadPublished: (@Sendable () -> Void)? = nil,
                allocate: @escaping @Sendable (StorageBinding) throws -> StoredObjectReference) throws {
        guard maximumBytes > 0, maximumImageBytes.map({ $0 > 0 }) ?? true else { throw ResourceProviderError.configurationInvalid }
        var values: [StorageBinding: any UploadTransport] = [:]
        for transport in transports {
            _ = try registry.storage(for: transport.binding)
            guard transport.capabilities.maximumBytes > 0,
                  !Self.sessionModes(transport).isEmpty,
                  Set(transport.capabilities.modes).count == transport.capabilities.modes.count,
                  transport.capabilities.modes.allSatisfy(\.isUpload)
            else { throw ResourceProviderError.configurationInvalid }
            guard values.updateValue(transport, forKey: transport.binding) == nil else { throw ResourceProviderError.configurationInvalid }
        }
        guard values[registry.defaultBinding] != nil else { throw ResourceProviderError.configurationInvalid }
        self.resolve = resolve; self.registry = registry; self.transports = values
        self.maximumBytes = maximumBytes; self.allocate = allocate; self.supportsAvatars = supportsAvatars
        self.maximumImageBytes = maximumImageBytes
        self.onUploadPublished = onUploadPublished
    }
    public func capabilities() throws -> ResourceCapabilities {
        let transport = transports[registry.defaultBinding]!
        let supported = transport.capabilities
        let limit = min(maximumBytes, supported.maximumBytes)
        return try .init(uploadModes: Self.sessionModes(transport), maximumBytes: limit,
            allowedUsages: supportsAvatars ? [.messageAttachment,.userAvatar,.groupAvatar] : [.messageAttachment],
            maximumParts: (transport as? any MultipartUploadTransport)?.maximumParts ?? 0, backgroundTransfer: transport is any BackgroundUploadTransport,
            maximumImageBytes: maximumImageBytes.map { min($0, limit) })
    }
    public func create(_ request: ResourceUploadRequest, actor: UserID, device: DeviceID) async throws -> ResourceUploadSession {
        guard request.clientPreviews == nil else { throw ResourceValidationError.invalidUploadRequest }
        let home = request.usage.home(actorUserID: actor)
        let store = try await resolve(home, request.usage, actor, device)
        let now = Date()
        let row = try await store.create(request: request, home: home, actor: actor, device: device,
            allocate: {
                if !supportsAvatars {
                    guard case .messageAttachment = request.usage else { throw ResourceProviderError.unsupportedCapability }
                }
                if request.contentType.hasPrefix("image/"), let maximumImageBytes {
                    guard request.byteCount <= maximumImageBytes else { throw ResourceProviderError.unsupportedCapability }
                }
                guard let transport = transports[registry.defaultBinding],
                      Self.sessionModes(transport).contains(where: request.clientModes.contains),
                      request.byteCount <= min(maximumBytes, transport.capabilities.maximumBytes)
                else { throw ResourceProviderError.unsupportedCapability }
                let placement = try allocate(registry.defaultBinding)
                guard placement.binding == registry.defaultBinding else { throw ResourceProviderError.configurationInvalid }
                return placement
            }, expiresAt: now.addingTimeInterval(3600), now: now)
        return try session(row, home: home)
    }
    public func status(_ locator: ResourceUploadLocator, actor: UserID, device: DeviceID) async throws -> ResourceUploadSession {
        let (_, row, request) = try await context(locator, actor: actor, device: device)
        let parts: [ResourceUploadPart]
        if [.created,.uploading,.finalizing].contains(row.phase), let transport = transports[row.placement.binding] as? any MultipartUploadTransport,
           Self.sessionModes(transport).first(where: request.clientModes.contains) == .httpPartPut {
            parts = try await transport.confirmedParts(mediaID: request.mediaID, byteCount: request.byteCount, checksum: request.checksum)
        } else { parts = [] }
        return try session(row, home: locator.home, parts: parts)
    }
    public func previews(_ input: ResourcePreviewSubmission, actor: UserID, device: DeviceID) async throws -> ResourcePreviewTargets {
        let (store, row, request) = try await context(input.locator, actor: actor, device: device)
        let deadline = min(row.expiresAt, store.authorizationExpiresAt ?? row.expiresAt, Date().addingTimeInterval(120))
        guard row.generation == input.generation, [.created, .uploading].contains(row.phase), deadline > Date(),
              let manifest = request.previewManifest, let dimensions = request.clientImageDimensions,
              let reservations = store as? any ResourcePreviewReserving
        else { throw ResourceProviderError.preconditionFailed }
        let storage = try registry.storage(for: row.placement.binding)
        if let previews = input.previews {
            guard !(storage is any DirectPreviewUploading), previews.matches(dimensions),
                  try ResourcePreviewManifest(previews) == manifest else { throw ResourceProviderError.integrityMismatch }
        } else if !(storage is any DirectPreviewUploading) { return .supply }

        let outputs = try await reservations.reservePreviews(for: row, actor: uuid(actor), device: uuid(device), allocate: allocate)
        guard let thumbnail = outputs[320], let poster = outputs[1280],
              thumbnail.binding == row.placement.binding, poster.binding == row.placement.binding,
              Set([thumbnail.placementID, poster.placementID, row.placement.placementID]).count == 3
        else { throw ResourceProviderError.configurationInvalid }
        let result: ResourcePreviewTargets
        if let direct = storage as? any DirectPreviewUploading {
            result = .direct(
                thumbnail: try await direct.previewPlan(thumbnail, part: manifest.thumbnail, expiresAt: deadline),
                poster: try await direct.previewPlan(poster, part: manifest.poster, expiresAt: deadline))
        } else if let previews = input.previews {
            _ = try await ResourcePreviewWriter.storePreviews(previews, outputs: outputs, registry: registry)
            result = .stored
        } else { throw ResourceProviderError.preconditionFailed }
        let current = try await store.upload(session: row.sessionID, actor: uuid(actor), device: uuid(device))
        guard current.generation == row.generation, [.created, .uploading].contains(current.phase), deadline > Date()
        else { throw ResourceProviderError.preconditionFailed }
        return result
    }

    public func targets(_ input: ResourceUploadTargetsRequest, actor: UserID, device: DeviceID) async throws -> [ResourceTransferPlan] {
        try Task.checkCancellation()
        let locator = input.locator
        let (store, row, request) = try await context(locator, actor: actor, device: device)
        try Task.checkCancellation()
        guard row.generation == input.generation else { throw ResourceProviderError.preconditionFailed }
        guard [.created,.uploading].contains(row.phase), row.expiresAt > Date(),
              let transport = transports[row.placement.binding] else { throw ResourceProviderError.preconditionFailed }
        guard let mode = Self.sessionModes(transport).first(where: request.clientModes.contains) else { throw ResourceProviderError.unsupportedCapability }
        let instant = Date()
        let deadline: Date
        if input.background {
            guard case .messageAttachment = request.usage, [.httpPut, .httpPartPut].contains(mode),
                  transport is any BackgroundUploadTransport,
                  let deviceExpiry = store.backgroundDelegationExpiresAt, deviceExpiry>instant
            else { throw ResourceProviderError.unsupportedCapability }
            // New exact-object delegation, not an extension of activation/presentation authority.
            deadline = min(row.expiresAt,deviceExpiry,instant.addingTimeInterval(900))
        } else { deadline = min(row.expiresAt,store.authorizationExpiresAt ?? row.expiresAt,instant.addingTimeInterval(120)) }
        let plans: [ResourceTransferPlan]
        if input.background, let background = transport as? any BackgroundUploadTransport {
            plans = try await background.backgroundPlans(mode: mode, mediaID:request.mediaID,contentType:request.contentType,
                byteCount:request.byteCount,checksum:request.checksum,requestedParts:input.partNumbers,
                sessionID:locator.sessionID,generation:row.generation,issuedAt:instant,expiresAt:deadline)
            guard (mode != .httpPut || (input.partNumbers.isEmpty && plans.count == 1)), plans.allSatisfy({ plan in
                guard let grant=plan.backgroundAuthorization else { return false }
                guard plan.mode == mode, grant.sessionID == locator.sessionID, grant.generation == row.generation,
                      grant.mediaID == request.mediaID, grant.expiresAt <= deadline else { return false }
                switch grant.scope {
                case .part(let number):
                    return mode == .httpPartPut && plan.partNumber == number && plan.byteRange.map { $0.upperBound < request.byteCount } == true
                case .whole(let bytes, let hash):
                    return mode == .httpPut && bytes == request.byteCount && hash == request.checksum &&
                        plan.expectedByteCount == bytes && plan.checksum == hash && plan.partNumber == nil && plan.byteRange == nil
                }
            }) else { throw ResourceProviderError.integrityMismatch }
        } else if mode == .httpPartPut, let multipart = transport as? any MultipartUploadTransport {
            plans = try await multipart.partPlans(mediaID: request.mediaID, contentType: request.contentType, byteCount: request.byteCount, checksum: request.checksum, requestedParts: input.partNumbers, expiresAt: deadline)
            guard plans.allSatisfy({ $0.mode == .httpPartPut && $0.byteRange != nil && $0.partNumber != nil && $0.expiresAt <= deadline }) else { throw ResourceProviderError.integrityMismatch }
        } else {
            guard input.partNumbers.isEmpty else { throw ResourceProviderError.unsupportedCapability }
            let plan = try await transport.plan(mode: mode, mediaID: request.mediaID, contentType: request.contentType, byteCount: request.byteCount, checksum: request.checksum, expiresAt: deadline)
            guard plan.mode == mode, plan.expectedByteCount == request.byteCount, plan.checksum == request.checksum,
                  plan.expiresAt <= deadline, plan.byteRange == nil, plan.partNumber == nil else { throw ResourceProviderError.integrityMismatch }
            plans = [plan]
        }
        // Recheck after signing, including device/owner changes that occurred during adapter I/O.
        let current = try await store.upload(session: row.sessionID, actor: uuid(actor), device: uuid(device))
        try Task.checkCancellation()
        guard current.generation == row.generation, [.created,.uploading].contains(current.phase),
              current.expiresAt > Date(), plans.allSatisfy({ $0.expiresAt <= current.expiresAt && $0.expiresAt > Date() })
        else { throw ResourceProviderError.preconditionFailed }
        return plans
    }
    public func finalize(_ input: ResourceUploadFinalizeRequest, actor: UserID, device: DeviceID) async throws -> ResourceUploadSession {
        let locator = input.locator
        let (store, before, request) = try await context(locator, actor: actor, device: device)
        guard let selectedTransport = transports[before.placement.binding] else { throw ResourceProviderError.configurationInvalid }
        let multipart = Self.sessionModes(selectedTransport).first(where: request.clientModes.contains) == .httpPartPut ? selectedTransport as? any MultipartUploadTransport : nil
        if before.phase != .completed {
            if let multipart {
                let confirmed = try await multipart.confirmedParts(mediaID: request.mediaID, byteCount: request.byteCount, checksum: request.checksum)
                guard confirmed == input.parts, confirmed.reduce(Int64(0), { $0 + $1.byteCount }) == request.byteCount else { throw ResourceProviderError.preconditionFailed }
            } else { guard input.parts.isEmpty else { throw ResourceProviderError.unsupportedCapability } }
        }
        let claim = try await store.claimUploadFinalize(session: uuid(locator.sessionID), generation: input.generation, actor: uuid(actor), device: uuid(device), now: Date())
        if claim.phase == .completed {
            return try session(claim, home: locator.home)
        }
        guard let transport = transports[claim.placement.binding] else { throw ResourceProviderError.configurationInvalid }
        let storage = try registry.storage(for: claim.placement.binding)
        let digest = try request.checksum.sha256WireBytes()
        // The destination is persisted before I/O. A lost response is reconciled against it.
        let facts: StoredObjectFacts
        do {
            facts = try await storage.inspect(claim.placement)
        } catch ResourceProviderError.notFound {
            // A transport may stage for a different storage adapter. Both
            // ends must support native copy before bypassing storage.write.
            if storage is any NativeObjectCopying, let native = transport as? any NativeUploadPublishing {
                let expected = try StoredObjectFacts(reference: claim.placement, byteCount: request.byteCount, sha256: digest)
                facts = try await native.publish(mediaID: request.mediaID, parts: input.parts, expected: expected)
            } else {
                let stream: ResourceByteStream
                if let multipart { stream = try await multipart.completedParts(mediaID: request.mediaID, byteCount: request.byteCount, checksum: request.checksum, parts: input.parts) }
                else { stream = try await transport.completedBytes(mediaID: request.mediaID, byteCount: request.byteCount) }
                facts = try await storage.write(claim.placement, byteCount: request.byteCount, sha256: digest, bytes: stream)
            }
        }
        // Both reconciliation and a fresh write must honor the same provider-independent contract.
        // A successful adapter call alone cannot publish a different object or different bytes.
        guard facts.reference == claim.placement, facts.byteCount == request.byteCount, facts.sha256 == digest
        else { throw ResourceProviderError.integrityMismatch }
        let publisher = try await resolve(locator.home, request.usage, actor, device)
        try await publisher.publishUpload(claim, facts: facts, actor: uuid(actor), device: uuid(device), now: Date())
        onUploadPublished?()
        // Publication atomically schedules durable staging cleanup. Its provider I/O
        // must not turn an already completed upload into a failed finalize response.
        return try await status(locator, actor: actor, device: device)
    }

    /// Only the durable worker calls this for a claimed completed upload. Cleanup
    /// uses the frozen binding/request and never touches its published placement.
    package func cleanupStaging(request: ResourceUploadRequest, binding: StorageBinding) async throws {
        guard let transport = transports[binding] else { throw ResourceProviderError.configurationInvalid }
        if Self.sessionModes(transport).first(where: request.clientModes.contains) == .httpPartPut {
            guard let multipart = transport as? any MultipartUploadTransport else { throw ResourceProviderError.configurationInvalid }
            try await multipart.abortParts(mediaID: request.mediaID, byteCount: request.byteCount, checksum: request.checksum)
        }
        try Task.checkCancellation()
        try await transport.abort(mediaID: request.mediaID)
    }
    public func cancel(_ input: ResourceUploadCancelRequest, actor: UserID, device: DeviceID) async throws -> ResourceUploadSession {
        let locator = input.locator
        let (store, _, request) = try await context(locator, actor: actor, device: device)
        let row = try await store.cancelUpload(session: uuid(locator.sessionID), generation: input.generation, actor: uuid(actor), device: uuid(device), now: Date())
        // Exact destination delete leaves a persistent fence against a late finalize copy.
        try await registry.storage(for: row.placement.binding).delete(row.placement)
        if let multipart = transports[row.placement.binding] as? any MultipartUploadTransport,
           Self.sessionModes(multipart).first(where: request.clientModes.contains) == .httpPartPut {
            try await multipart.abortParts(mediaID: request.mediaID,byteCount: request.byteCount,checksum: request.checksum)
        }
        return try session(row, home: locator.home)
    }
    private static func sessionModes(_ transport: any UploadTransport) -> [ResourceTransferMode] {
        // Multipart needs durable part state and finalize receipts before it can be advertised.
        transport.capabilities.modes.filter { $0 == .httpPut || $0 == .httpFormPost || ($0 == .httpPartPut && transport is any MultipartUploadTransport) }
    }
    private func context(_ locator: ResourceUploadLocator, actor: UserID, device: DeviceID) async throws -> (any ResourceLifecyclePort,ResourceUploadSnapshot,ResourceUploadRequest) {
        let lookup = try await resolve(locator.home, nil, actor, device)
        let sessionID = try uuid(locator.sessionID)
        let usage = try await lookup.uploadUsage(session: sessionID, actor: uuid(actor), device: uuid(device))
        guard usage.home(actorUserID: actor) == locator.home else { throw MediaStoreError.uploadNotAuthorized }
        let store = try await resolve(locator.home, usage, actor, device)
        let current = try await store.upload(session: sessionID, actor: uuid(actor), device: uuid(device))
        guard current.request.usage == usage else { throw MediaStoreError.uploadNotAuthorized }
        return (store, current, current.request)
    }
    private func session(_ row: ResourceUploadSnapshot, home: ResourceHome, parts: [ResourceUploadPart] = []) throws -> ResourceUploadSession {
        let state: ResourceUploadSessionState
        switch row.phase {
        case .created: state = .created
        case .uploading: state = .uploading
        case .finalizing: state = .finalizing
        case .completed: state = .completed
        case .cancelled: state = .cancelled
        case .expired: state = .expired
        case .failed: state = .failed
        }
        let resourceState: ResourceState
        switch row.mediaPhase {
        case .available: resourceState = .ready
        case .scanning: resourceState = .scanning
        case .expired: resourceState = .deletionPending
        case .failed: resourceState = .rejected
        case .pendingUpload: resourceState = row.phase == .finalizing ? .verifying : .pending
        }
        return try .init(locator: .init(home: home, sessionID: .init(uuid: row.sessionID)), mediaID: .init(uuid: row.mediaID),
                         generation: row.generation, state: state, resourceState: resourceState,
                         expiresAt: row.expiresAt, bindableUntil: resourceState == .ready ? row.expiresAt : nil, confirmedParts: parts)
    }
    private func uuid<T>(_ identifier: Identifier<T>) throws -> UUID where T: IdentifierTag {
        guard let value = UUID(uuidString: identifier.rawValue) else { throw ResourceProviderError.configurationInvalid }
        return value
    }
}
