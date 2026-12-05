import Foundation

public struct RealtimeJournalDeviceKey: Codable, Hashable, Sendable {
    public let userID: UUID
    public let deviceID: UUID
    public init(userID: UUID, deviceID: UUID) { self.userID = userID; self.deviceID = deviceID }
}
public struct RealtimeJournalUserControl: Codable, Equatable, Sendable {
    public let userID: UUID
    public let controlVersion: Int64
    public let membershipDiscoveryVersion: Int64
    public let sessionControlVersion: Int64
    public init(userID: UUID, controlVersion: Int64, membershipDiscoveryVersion: Int64, sessionControlVersion: Int64) {
        self.userID = userID; self.controlVersion = controlVersion
        self.membershipDiscoveryVersion = membershipDiscoveryVersion; self.sessionControlVersion = sessionControlVersion
    }
}
public struct RealtimeJournalDeviceControl: Codable, Equatable, Sendable {
    public let userID: UUID
    public let deviceID: UUID
    public let latestChangeVersion: Int64
    public init(userID: UUID, deviceID: UUID, latestChangeVersion: Int64) {
        self.userID = userID; self.deviceID = deviceID; self.latestChangeVersion = latestChangeVersion
    }
}
/// Complete requested users/devices and their control floors share the journal
/// cut's MVCC snapshot. Membership versions signal discovery; they grant nothing.
public struct RealtimeJournalUserSnapshot: Codable, Equatable, Sendable {
    public let identity: RealtimeJournalSourceIdentity
    public let observedAt: Date
    public let cuts: [RealtimeJournalPartitionCut]
    public let requestedUserIDs: [UUID]
    public let requestedDeviceKeys: [RealtimeJournalDeviceKey]
    public let users: [RealtimeJournalUserControl]
    public let devices: [RealtimeJournalDeviceControl]
    public init(identity: RealtimeJournalSourceIdentity, observedAt: Date, cuts: [RealtimeJournalPartitionCut],
                requestedUserIDs: [UUID], requestedDeviceKeys: [RealtimeJournalDeviceKey],
                users: [RealtimeJournalUserControl], devices: [RealtimeJournalDeviceControl]) {
        self.identity = identity; self.observedAt = observedAt; self.cuts = cuts
        self.requestedUserIDs = requestedUserIDs; self.requestedDeviceKeys = requestedDeviceKeys
        self.users = users; self.devices = devices
    }
}
public protocol RealtimeJournalUserSnapshotStore: Sendable {
    func userSnapshot(userIDs: [UUID], deviceIDs: [RealtimeJournalDeviceKey], partitionIDs: [Int],
                      minimumPublishedThrough: [Int: Int64]) async throws -> RealtimeJournalUserSnapshot
}

public protocol RealtimeJournalPublisherLeaseReading: Sendable {
    /// Read the source database's actual publisher authority, sampling its clock.
    /// Caller deducts the full request duration before deriving a local deadline.
    func currentPublisherLease(partitionID: Int) async throws -> RealtimePartitionLease?
}
