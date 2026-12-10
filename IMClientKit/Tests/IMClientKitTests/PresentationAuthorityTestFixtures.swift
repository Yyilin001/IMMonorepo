@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing
import Foundation
import IMCore

// Explicit genesis observations for existing transport/content fixtures. Wire
// decoding still requires authorityVersion; production has no versionless API.
extension PresentationAuthorityVersion {
    static func fixture(_ key: ProfileViewLookupKey, contextRevision: UInt64 = 0, controlSequence: UInt64 = 0,
                        permissionRevision: UInt64 = 0) -> Self {
        let room: RoomID?
        switch key.context {
        case .relationship: room = nil
        case .directConversation: room = try! RoomID("00000000-0000-4000-8000-00000000d1ec")
        case .room(let value), .groupJoinReview(let value): room = value
        }
        return try! .init(controlSequence: controlSequence, roomID: room,
            membershipRevision: room == nil ? 0 : contextRevision, permissionRevision: permissionRevision)
    }
}
extension PresentationAccessLease {
    init(actorUserID: UserID, deviceID: DeviceID, key: ProfileViewLookupKey,
         profileRevision: ProfileRevision, visibilityRevision: ProfileRevision,
         contextRevision: UInt64, observedAt: Date, validUntil: Date) throws {
        try self.init(actorUserID: actorUserID, deviceID: deviceID, key: key,
            profileRevision: profileRevision, visibilityRevision: visibilityRevision, contextRevision: key.context == .relationship ? 0 : contextRevision,
            authorityVersion: .fixture(key, contextRevision: contextRevision), observedAt: observedAt, validUntil: validUntil)
    }
}
extension ProfilePresentationBatchEntry {
    static func unavailable(_ key: ProfileViewLookupKey) -> Self {
        .unavailable(try! .init(key: key, authorityVersion: .fixture(key)))
    }
}

import IMClientKit
extension ReceivedAuthorPresentationEntry {
    static func unavailable(_ key: ProfileViewLookupKey, until: ContinuousClock.Instant) -> Self {
        .unavailable(try! .init(key: key, authorityVersion: .fixture(key)), until: until)
    }
}
extension ProfilePresentationBatch {
    init(presentations: [ProfileViewLookupKey: AuthorizedProfilePresentation], unavailable: Set<ProfileViewLookupKey>,
         serverNow: Date, avatars: [ProfileViewLookupKey: ResourceAvatarAccess] = [:], retryable: Set<ProfileViewLookupKey> = []) {
        self.init(presentations: presentations, denials: Dictionary(uniqueKeysWithValues: unavailable.map { ($0, .fixture($0)) }),
            serverNow: serverNow, avatars: avatars, retryable: retryable)
    }
}


extension AuthorPresentationDelta {
    init(streamID: UUID, viewID: UUID, sequence: UInt64, actorUserID: UserID, deviceID: DeviceID,
         roomID: RoomID, batch: ProfilePresentationBatchResponse, retryAfterMilliseconds: Int64? = nil) throws {
        try self.init(streamID: streamID, viewID: viewID, sequence: sequence, actorUserID: actorUserID,
            deviceID: deviceID, roomID: roomID, serverViewAgeMilliseconds: 0, batch: batch,
            retryAfterMilliseconds: retryAfterMilliseconds)
    }
}
extension AuthorPresentationReceipt {
    init(streamID: UUID, viewID: UUID, roomID: RoomID, sequence: UInt64, userIDs: [UserID]) throws {
        try self.init(streamID: streamID, viewID: viewID, roomID: roomID, sequence: sequence,
            userIDs: userIDs, minimumRemainingMilliseconds: 120_000)
    }
}


extension ResourceAvatarAccess {
    init(mediaID: MediaID, variantID: ResourceVariantID, version: Int64,
         checksum: ResourceChecksum, plan: ResourceTransferPlan) throws {
        try self.init(mediaID: mediaID, variantID: variantID, version: version,
            checksum: checksum, byteCount: plan.expectedByteCount, plan: plan)
    }
}


extension ResourceDownloadCache {
    func avatar(_ access: ResourceAvatarAccess, home: ResourceHome) async throws -> ResourceCachedFile {
        let plan = try #require(access.plan)
        let remaining = plan.expiresAt.timeIntervalSinceNow
        let deadline = ContinuousClock.now + .seconds(max(0, remaining))
        return try await avatar(.init(avatar: access, home: home, deadline: deadline,
            downloadDeadline: deadline, validate: { true }))
    }
}
