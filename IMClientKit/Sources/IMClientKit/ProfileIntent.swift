import Foundation
import IMCore

/// Account-owned staged source; upload identity remains stable across recovery.
public struct ProfileAvatarUpload: Equatable, Codable, Sendable {
    public let id: UUID
    public let localAssetID: LocalResourceAssetID
    public let displayName: String
    public let contentType: String
    public let byteCount: Int64
    public init(id: UUID, localAssetID: LocalResourceAssetID, displayName: String, contentType: String, byteCount: Int64) throws {
        guard contentType.hasPrefix("image/"), byteCount > 0, byteCount <= 50 * 1_024 * 1_024,
              displayName.utf8.count <= 1024, contentType.utf8.count <= 256 else { throw OperationWorkError.invalidRecord }
        self.id = id; self.localAssetID = localAssetID; self.displayName = displayName; self.contentType = contentType; self.byteCount = byteCount
    }
    private enum CodingKeys: String, CodingKey { case id, localAssetID, displayName, contentType, byteCount }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: values.decode(UUID.self, forKey: .id), localAssetID: values.decode(LocalResourceAssetID.self, forKey: .localAssetID), displayName: values.decode(String.self, forKey: .displayName), contentType: values.decode(String.self, forKey: .contentType), byteCount: values.decode(Int64.self, forKey: .byteCount))
    }

}
public struct ProfileAvatarImport: Equatable, Codable, Sendable {
    public let id: UUID
    public let request: ResourceImportRequest
    public init(id: UUID, request: ResourceImportRequest) throws {
        guard request.targetUsage == .userAvatar else { throw OperationWorkError.invalidRecord }
        self.id = id; self.request = request
    }
    private enum CodingKeys: String, CodingKey { case id, request }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: values.decode(UUID.self, forKey: .id), request: values.decode(ResourceImportRequest.self, forKey: .request))
    }
}
public enum ProfileAvatarPreparation: Equatable, Codable, Sendable {
    case upload(ProfileAvatarUpload), serverImport(ProfileAvatarImport)
    public var transferID: ManagedResourceTransferID {
        switch self { case .upload(let value): .upload(value.id); case .serverImport(let value): .serverImport(value.id) }
    }
}
public struct ProfileIntent: Equatable, Codable, Sendable {
    public let id: UUID
    public let accountID: UserID
    public let operationID: ProfileUpdateOperationID
    public let expectedRevision: ProfileRevision
    public let patch: ProfilePatch
    public let avatarPreparation: ProfileAvatarPreparation?
    public var avatarUpload: ProfileAvatarUpload? { if case .upload(let value) = avatarPreparation { value } else { nil } }
    public var avatarImport: ProfileAvatarImport? { if case .serverImport(let value) = avatarPreparation { value } else { nil } }
    public let deadline: Date
    public let workID: UUID?
    public init(id: UUID, accountID: UserID, operationID: ProfileUpdateOperationID, expectedRevision: ProfileRevision, patch: ProfilePatch, avatarUpload: ProfileAvatarUpload?, deadline: Date, workID: UUID?) {
        self.init(id: id, accountID: accountID, operationID: operationID, expectedRevision: expectedRevision, patch: patch,
                  avatarPreparation: avatarUpload.map(ProfileAvatarPreparation.upload), deadline: deadline, workID: workID)
    }
    public init(id: UUID, accountID: UserID, operationID: ProfileUpdateOperationID, expectedRevision: ProfileRevision, patch: ProfilePatch, avatarPreparation: ProfileAvatarPreparation?, deadline: Date, workID: UUID?) {
        self.id = id; self.accountID = accountID; self.operationID = operationID; self.expectedRevision = expectedRevision
        self.patch = patch; self.avatarPreparation = avatarPreparation; self.deadline = deadline; self.workID = workID
    }
}
public struct ProfileIntentStatus: Equatable, Sendable {
    public enum Phase: Sendable { case waitingToSubmit, preparingAvatar, confirming, committed, needsAttention, closed }
    public let intent: ProfileIntent
    public let phase: Phase
    public let canReplace: Bool
    public let sourceRetained: Bool
    public let currentSnapshot: ProfileView?
    public init(intent: ProfileIntent, phase: Phase, currentSnapshot: ProfileView?, sourceRetained: Bool, canReplace: Bool = false) {
        self.intent = intent; self.phase = phase; self.currentSnapshot = currentSnapshot; self.canReplace = canReplace
        self.sourceRetained = sourceRetained
    }
}
public protocol ProfileAvatarPreparing: Sendable {
    /// Returns only after the durable upload with this exact identity is Ready.
    func ensureReady(_ upload: ProfileAvatarUpload) async throws -> AvatarReference
}
public protocol ProfileIntentManaging: Sendable {
    func currentProfile() async throws -> ProfileView
    func localProfile() async throws -> ProfileView?
    func refreshProfile() async throws -> ProfileView
    func pendingIntent() async throws -> ProfileIntent?
    func enqueue(expectedRevision: ProfileRevision, patch: ProfilePatch, avatarUpload: ProfileAvatarUpload?) async throws -> ProfileIntent
    func enqueueImportedAvatar(expectedRevision: ProfileRevision, patch: ProfilePatch, source: ProfileAvatarImport) async throws -> ProfileIntent
    func resumeOrReapply(intentID: UUID) async throws -> ProfileIntent
    func discard(intentID: UUID) async throws
    func observe(intentID: UUID) async -> AsyncThrowingStream<ProfileIntentStatus, Error>
}
