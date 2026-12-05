import IMServerContracts
import Foundation
import IMCore

package struct ProfileControlSnapshot: Sendable {
    package let rows: [ProfileControlFacts]; package let observedAt: Date; package let deviceExpiresAt: Date
    package let controlSequence: UInt64
    package init(rows: [ProfileControlFacts], observedAt: Date, deviceExpiresAt: Date, controlSequence: UInt64 = 0) {
        self.rows = rows; self.observedAt = observedAt; self.deviceExpiresAt = deviceExpiresAt
        self.controlSequence = controlSequence
    }
}
package struct ProfileControlFacts: Sendable, Equatable {
    package let view: ProfileView?; package let directRoomID: UUID?; package let directRouteEpoch: Int64?; package let directShardID: String?
    package let relationshipAllowed: Bool; package let relationshipUpdatedAt: Date?
    package let contactAlias: ContactAlias?
    package let relationshipRevision, outgoingBlockRevision, incomingBlockRevision: UInt64
    package init(view: ProfileView?, directRoomID: UUID?, directRouteEpoch: Int64?, directShardID: String?,
         relationshipAllowed: Bool, relationshipUpdatedAt: Date?, contactAlias: ContactAlias? = nil,
         relationshipRevision: UInt64 = 0, outgoingBlockRevision: UInt64 = 0, incomingBlockRevision: UInt64 = 0) {
        self.view = view; self.directRoomID = directRoomID; self.directRouteEpoch = directRouteEpoch
        self.directShardID = directShardID; self.relationshipAllowed = relationshipAllowed
        self.relationshipUpdatedAt = relationshipUpdatedAt; self.contactAlias = contactAlias
        self.relationshipRevision = relationshipRevision; self.outgoingBlockRevision = outgoingBlockRevision
        self.incomingBlockRevision = incomingBlockRevision
    }
    func sameAuthorizationFacts(as other: Self) -> Bool { self == other }
}

package struct ProfileControlRequest: Sendable {
    package let keys: [ProfileViewLookupKey]
    package let actor: UserID
    package let device: DeviceID

    package init(keys: [ProfileViewLookupKey], actor: UserID, device: DeviceID) {
        self.keys = keys; self.actor = actor; self.device = device
    }

    package func validate() throws {
        guard actor.uuidValue != nil, device.uuidValue != nil, !keys.isEmpty, keys.count <= 100,
              keys.allSatisfy({ $0.userID.uuidValue != nil })
        else { throw ProfileViewReadError.invalidRequest }
    }
}


package enum ProfileControlBatchError: Error, Equatable { case deadlineExceeded, closed, corruptResult, staleSnapshot }

package protocol ProfileControlReading: Sendable {
    func readMany(_ requests: [ProfileControlRequest], deadline: ContinuousClock.Instant) async throws -> [Result<ProfileControlSnapshot, any Error>]
    func close() async
}

extension ProfileControlReading {
    package func read(_ request: ProfileControlRequest, deadline: ContinuousClock.Instant) async throws -> ProfileControlSnapshot {
        let values = try await readMany([request], deadline: deadline)
        guard values.count == 1 else { throw ProfileControlBatchError.corruptResult }
        return try values[0].get()
    }
}
