import Foundation
import IMClientKit
import IMCore

/// A source selection is descriptive context, never an access grant.
struct AvatarResourceSelection: Equatable, Sendable {
    let key: ResourceKey
    let source: ResourceMessageSource
    let displayName: String
    var importSource: ResourceImportSource { .message(location: source.location, mediaID: key.mediaID, variantID: nil) }
}

protocol GroupAvatarManaging: Sendable {
    func load(roomID: RoomID) async throws -> GroupAvatarManagementSnapshot
    func pending(roomID: RoomID) async throws -> [GroupAvatarIntent]
    func pendingIntent(roomID: RoomID, operationID: GroupAvatarOperationID) async throws -> GroupAvatarIntent?
    func change(roomID: RoomID, expectedRevision: UInt64, image: StagedConversationAttachment?) async throws
    func changeUsingResource(roomID: RoomID, expectedRevision: UInt64, selection: AvatarResourceSelection) async throws
    func act(roomID: RoomID, operationID: GroupAvatarOperationID, action: GroupAvatarManagementAction) async throws
}

/// iOS value adapter; authority, durable commands and recovery live in ClientKit.
actor GroupAvatarManagementService: GroupAvatarManaging {
    nonisolated let business: GroupAvatarService
    init(actorUserID: UserID, deviceID: DeviceID, store: GRDBLocalSyncStore,
         intents: GroupAvatarIntentEngine, reader: any GroupAvatarPresentationReading,
         capabilities: any ResourceCapabilityReading, resources: ResourceCenter,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        business = .init(actorUserID: actorUserID, deviceID: deviceID, store: store, intents: intents,
            reader: reader, capabilities: capabilities, resources: resources, now: now)
    }
    func load(roomID: RoomID) async throws -> GroupAvatarManagementSnapshot { try await business.load(roomID: roomID) }
    func pending(roomID: RoomID) async throws -> [GroupAvatarIntent] { try await business.pending(roomID: roomID) }
    func pendingIntent(roomID: RoomID, operationID: GroupAvatarOperationID) async throws -> GroupAvatarIntent? { try await business.pendingIntent(roomID: roomID, operationID: operationID) }
    func change(roomID: RoomID, expectedRevision: UInt64, image: StagedConversationAttachment?) async throws {
        _ = try await business.change(roomID: roomID, expectedRevision: expectedRevision,
            image: image.map { .init(id: $0.id, localAssetID: $0.localAssetID, contentType: $0.contentType, byteCount: $0.byteCount) })
    }
    func changeUsingResource(roomID: RoomID, expectedRevision: UInt64, selection: AvatarResourceSelection) async throws {
        try await business.changeUsingResource(roomID: roomID, expectedRevision: expectedRevision, selection: .init(key: selection.key, source: selection.source))
    }
    func act(roomID: RoomID, operationID: GroupAvatarOperationID, action: GroupAvatarManagementAction) async throws { try await business.act(roomID: roomID, operationID: operationID, action: action) }
    func close() async { await business.close() }
}
