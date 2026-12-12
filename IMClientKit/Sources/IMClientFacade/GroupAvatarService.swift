import Foundation
import IMClientRuntime
import IMCore

public struct GroupAvatarManagementSnapshot: Sendable {
    public enum Access: Sendable {
        case authorized(Authority)
        case forbidden
        case unavailable
    }
    public struct Authority: Sendable {
        public let state: GroupAvatarState
        public let canManage: Bool
        public let deadline: ContinuousClock.Instant
        // nil means uploads are not currently admitted, including an offline
        // capability read. Removing an existing avatar needs no new upload.
        public let maximumUploadBytes: Int64?
        public init(state: GroupAvatarState, canManage: Bool, deadline: ContinuousClock.Instant, maximumUploadBytes: Int64?) {
            self.state = state; self.canManage = canManage; self.deadline = deadline; self.maximumUploadBytes = maximumUploadBytes
        }
    }
    public init(access: Access, pending: [GroupAvatarIntent]) { self.access = access; self.pending = pending }
    public let access: Access
    public let pending: [GroupAvatarIntent]
}

public enum GroupAvatarManagementAction: Sendable {
    case retry, query, closeIfAbsent, cancel, abandon
    case replace(expectedRevision: UInt64)
}

public enum GroupAvatarManagementError: Error, Equatable {
    case forbidden, unavailable, revisionChanged, pendingDecision, imageUnsupported, imageTooLarge, invalidDraft
}

/// Account lifetime orchestration. Only logical commands and local asset IDs
/// enter the journal; readers and transfer engines contain the transport choice.
public actor GroupAvatarService {
    public nonisolated let presentations: GroupAvatarPresentationRepository
    private let actorUserID: UserID
    private let deviceID: DeviceID
    private let store: GRDBLocalSyncStore
    private let intents: GroupAvatarIntentEngine
    private let reader: any GroupAvatarPresentationReading
    private let capabilities: any ResourceCapabilityReading
    private let resources: ResourceCenter
    private let now: @Sendable () -> ContinuousClock.Instant
    private let operations = ResourceOperationScope(limit: 16)
    private var changingRooms: Set<RoomID> = []
    private var closed = false

    public init(actorUserID: UserID, deviceID: DeviceID, store: GRDBLocalSyncStore,
         intents: GroupAvatarIntentEngine,
         reader: any GroupAvatarPresentationReading, capabilities: any ResourceCapabilityReading,
         resources: ResourceCenter, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.actorUserID = actorUserID; self.deviceID = deviceID; self.store = store
        self.intents = intents; self.reader = reader
        self.presentations = .init(actorUserID: actorUserID, deviceID: deviceID, reader: reader,
            minimumRevision: { try await store.groupAvatarRevision(roomID: $0) }, localDisplay: store.displayJournal)
        self.capabilities = capabilities; self.resources = resources; self.now = now
    }

    public func load(roomID: RoomID) async throws -> GroupAvatarManagementSnapshot {
        try requireOpen()
        return try await operations.run { try await self.performLoad(roomID: roomID) }
    }

    public func changeUsingResource(roomID: RoomID, expectedRevision: UInt64, selection: AvatarResourceSource) async throws {
        try requireOpen()
        try await operations.run {
            try await self.performResourceChange(roomID: roomID, expectedRevision: expectedRevision, selection: selection)
        }
    }
    private func performResourceChange(roomID: RoomID, expectedRevision: UInt64, selection: AvatarResourceSource) async throws {
        try requireOpen()
        guard changingRooms.insert(roomID).inserted else { throw GroupAvatarIntentError.busy }
        defer { changingRooms.remove(roomID) }
        guard try await readPending(roomID: roomID).isEmpty else { throw GroupAvatarManagementError.pendingDecision }
        let access = try await requireManagement(roomID: roomID, expectedRevision: expectedRevision)
        guard let detail = try await resources.details(for: selection.key), detail.descriptor.state == .ready,
              ["image/jpeg", "image/png"].contains(detail.descriptor.contentType), detail.descriptor.byteCount <= 50 * 1_024 * 1_024,
              try await resources.containsSource(selection.source, for: selection.key) else { throw GroupAvatarManagementError.invalidDraft }
        let request = try ResourceImportRequest(operationID: .init(uuid: UUID()), source: selection.importSource,
            targetUsage: .groupAvatar(roomID), targetMediaID: .init(uuid: UUID()))
        let command = try GroupAvatarCommand(operationID: .init(uuid: UUID()), roomID: roomID, expectedRevision: expectedRevision, mutation: .set(request.targetMediaID))
        try requireOpen()
        guard access.deadline > now() else { throw GroupAvatarManagementError.unavailable }
        _ = try await store.freezeGroupAvatarImportIntent(actorUserID: actorUserID, command: command, importJobID: UUID(), request: request)
        try? await intents.start(command.operationID)
    }

    public func pending(roomID: RoomID) async throws -> [GroupAvatarIntent] {
        try requireOpen()
        return try await operations.run { try await self.readPending(roomID: roomID) }
    }

    public func pendingIntent(roomID: RoomID, operationID: GroupAvatarOperationID) async throws -> GroupAvatarIntent? {
        try requireOpen()
        return try await operations.run { try await self.readPendingIntent(roomID: roomID, operationID: operationID) }
    }

    private func readPendingIntent(roomID: RoomID, operationID: GroupAvatarOperationID) async throws -> GroupAvatarIntent? {
        try requireOpen()
        guard let result = try await store.groupAvatarIntent(operationID) else { return nil }
        guard result.actorUserID == actorUserID, result.command.roomID == roomID else { throw GroupAvatarIntentError.accountMismatch }
        guard ![.committed, .cancelled].contains(result.stage),
              result.stage != .closed || result.closedDisposition == .awaitingDecision else { return nil }
        return result
    }

    @discardableResult public func change(roomID: RoomID, expectedRevision: UInt64, image: AvatarUploadSelection?) async throws -> GroupAvatarOperationID {
        try requireOpen()
        return try await operations.run { try await self.performChange(roomID: roomID, expectedRevision: expectedRevision, image: image) }
    }

    public func act(roomID: RoomID, operationID: GroupAvatarOperationID, action: GroupAvatarManagementAction) async throws {
        try requireOpen()
        try await operations.run { try await self.performAction(roomID: roomID, operationID: operationID, action: action) }
    }

    public func close() async {
        closed = true
        await operations.close()
        await presentations.close()
        await intents.close()
    }

    private func requireOpen() throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }

    private func readPending(roomID: RoomID) async throws -> [GroupAvatarIntent] {
        try requireOpen()
        let result = try await store.pendingGroupAvatarIntents(in: roomID)
        guard result.allSatisfy({ $0.actorUserID == actorUserID }) else { throw GroupAvatarIntentError.accountMismatch }
        return result
    }

    private func performLoad(roomID: RoomID) async throws -> GroupAvatarManagementSnapshot {
        let access: GroupAvatarManagementSnapshot.Access
        do { access = .authorized(try await authority(roomID: roomID)) }
        catch is CancellationError { throw CancellationError() }
        catch GroupAvatarReadError.forbidden { access = .forbidden }
        catch GroupAvatarManagementError.forbidden { access = .forbidden }
        catch { throw error }
        // Losing current membership must not hide recovery of one's old command.
        return try await .init(access: access, pending: readPending(roomID: roomID))
    }

    private func authority(roomID: RoomID) async throws -> GroupAvatarManagementSnapshot.Authority {
        try requireOpen()
        let started = now()
        let value = try await reader.readGroupAvatar(roomID: roomID)
        try requireOpen()
        guard value.actorUserID == actorUserID, value.deviceID == deviceID, value.state.roomID == roomID,
              value.state.revision >= (try await store.groupAvatarRevision(roomID: roomID)) else {
            throw GroupAvatarReadError.invalidResponse
        }
        let deadline = started.advanced(by: .milliseconds(value.validUntilUnixMilliseconds - value.serverNowUnixMilliseconds))
        var maximum: Int64?
        try requireOpen()
        if value.canManage {
            do {
                let supported = try await capabilities.capabilities()
                if supported.allowedUsages.contains(.groupAvatar), supported.uploadModes.contains(.httpPut) {
                    maximum = min(supported.maximumBytes, 10 * 1_024 * 1_024)
                }
            } catch is CancellationError { throw CancellationError() }
            catch let error as AuthSessionError where error != .credentialsUnavailable { throw error }
            catch { /* New uploads remain disabled; existing commands can recover. */ }
        }
        try requireOpen()
        guard deadline > now(), value.state.revision >= (try await store.groupAvatarRevision(roomID: roomID)) else {
            throw GroupAvatarManagementError.unavailable
        }
        return .init(state: value.state, canManage: value.canManage, deadline: deadline, maximumUploadBytes: maximum)
    }

    private func requireManagement(roomID: RoomID, expectedRevision: UInt64) async throws -> GroupAvatarManagementSnapshot.Authority {
        let result = try await authority(roomID: roomID)
        guard result.canManage else { throw GroupAvatarManagementError.forbidden }
        guard result.state.revision == expectedRevision else { throw GroupAvatarManagementError.revisionChanged }
        return result
    }

    private func validateImage(contentType: String, byteCount: Int64, authority: GroupAvatarManagementSnapshot.Authority) throws {
        guard let maximum = authority.maximumUploadBytes else { throw GroupAvatarManagementError.unavailable }
        guard ["image/jpeg", "image/png"].contains(contentType) else { throw GroupAvatarManagementError.imageUnsupported }
        guard byteCount > 0, byteCount <= maximum else { throw GroupAvatarManagementError.imageTooLarge }
    }

    private func performChange(roomID: RoomID, expectedRevision: UInt64, image: AvatarUploadSelection?) async throws -> GroupAvatarOperationID {
        try requireOpen()
        guard changingRooms.insert(roomID).inserted else { throw GroupAvatarIntentError.busy }
        defer { changingRooms.remove(roomID) }
        guard try await readPending(roomID: roomID).isEmpty else { throw GroupAvatarManagementError.pendingDecision }
        let access = try await requireManagement(roomID: roomID, expectedRevision: expectedRevision)
        let request: ResourceUploadRequest?
        let jobID: UUID?, mutation: GroupAvatarMutation
        if let image {
            try validateImage(contentType: image.contentType, byteCount: image.byteCount, authority: access)
            guard let asset = try await resources.localAsset(image.localAssetID), asset.availability == .local,
                  asset.purpose == .groupAvatar(roomID), try await store.resourceTransfer(id: image.id) == nil else { throw GroupAvatarManagementError.invalidDraft }
            try validateImage(contentType: asset.contentType.value, byteCount: asset.byteCount, authority: access)
            let upload = try ResourceUploadRequest(operationID: .init(uuid: image.id), mediaID: .init(uuid: image.id),
                usage: .groupAvatar(roomID), contentType: asset.contentType.value, byteCount: asset.byteCount,
                checksum: asset.checksum, clientModes: [.httpPut], displayName: asset.displayName,
                clientImageDimensions: asset.imageDimensions, clientPreviews: asset.previews)
            try requireOpen()
            request = upload; jobID = image.id; mutation = .set(upload.mediaID)
        } else { request = nil; jobID = nil; mutation = .remove }
        let command = try GroupAvatarCommand(operationID: .init(uuid: UUID()), roomID: roomID,
            expectedRevision: expectedRevision, mutation: mutation)
        try requireOpen()
        guard access.deadline > now() else { throw GroupAvatarManagementError.unavailable }
        if let request, let jobID, let image {
            _ = try await store.freezeGroupAvatarUploadIntent(actorUserID: actorUserID, command: command,
                uploadJobID: jobID, request: request, localAssetID: image.localAssetID)
        } else {
            _ = try await store.freezeGroupAvatarIntent(actorUserID: actorUserID, command: command, uploadJobID: nil)
        }
        // Failure now leaves a frozen command for account recovery, never a new ID.
        try? await intents.start(command.operationID)
        return command.operationID
    }

    private func performAction(roomID: RoomID, operationID: GroupAvatarOperationID, action: GroupAvatarManagementAction) async throws {
        try requireOpen()
        guard let original = try await store.groupAvatarIntent(operationID), original.actorUserID == actorUserID,
              original.command.roomID == roomID else { throw GroupAvatarIntentError.accountMismatch }
        try requireOpen()
        switch action {
        case .retry: _ = try await intents.retry(operationID)
        case .query: _ = try await intents.resolve(operationID, action: .query)
        case .closeIfAbsent: _ = try await intents.resolve(operationID, action: .closeIfAbsent)
        case .cancel: try await intents.cancel(operationID)
        case .abandon: try await intents.abandonClosed(operationID)
        case .replace(let expectedRevision):
            guard changingRooms.insert(roomID).inserted else { throw GroupAvatarIntentError.busy }
            defer { changingRooms.remove(roomID) }
            let access = try await requireManagement(roomID: roomID, expectedRevision: expectedRevision)
            if let jobID = original.uploadJobID {
                guard let job = try await store.resourceTransfer(id: jobID) else {
                    throw GroupAvatarManagementError.invalidDraft
                }
                try validateImage(contentType: job.request.contentType, byteCount: job.request.byteCount, authority: access)
                let lease = try await resources.borrowLocalOriginal(for: .upload(jobID))
                await lease.release()
            }
            try requireOpen()
            guard access.deadline > now() else { throw GroupAvatarManagementError.unavailable }
            let replacement = try await intents.replaceClosed(operationID, expectedRevision: expectedRevision)
            try? await intents.start(replacement)
        }
    }
}

public struct AvatarUploadSelection: Sendable {
    public let id: UUID
    public let localAssetID: LocalResourceAssetID
    public let contentType: String
    public let byteCount: Int64
    public init(id: UUID, localAssetID: LocalResourceAssetID, contentType: String, byteCount: Int64) {
        self.id = id; self.localAssetID = localAssetID; self.contentType = contentType; self.byteCount = byteCount
    }
}
public struct AvatarResourceSource: Sendable {
    public let key: ResourceKey
    public let source: ResourceMessageSource
    public init(key: ResourceKey, source: ResourceMessageSource) { self.key = key; self.source = source }
    var importSource: ResourceImportSource { .message(location: source.location, mediaID: key.mediaID, variantID: nil) }
}
