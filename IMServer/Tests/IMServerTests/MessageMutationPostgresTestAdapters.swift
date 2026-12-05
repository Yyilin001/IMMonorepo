import Foundation
import IMCore
import IMServerApplication
import IMServerContracts
import IMServerInfrastructure

import FluentKit

struct PostgresMessageEditStore: MessageEditStore {
    private let database: any Database
    private let contentReviewMode: ContentReviewMode
    private let identities: (any MembershipIdentitySnapshotValidating)?
    init(database: any Database, contentReviewMode: ContentReviewMode, identities: (any MembershipIdentitySnapshotValidating)? = nil) { self.database = database; self.contentReviewMode = contentReviewMode; self.identities = identities }
    func edit(command: EditMessageCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> MessageEditOutcome {
        try await database.transaction { transaction in
            try await PostgresMessageEditPersistence(transaction: transaction, contentReviewMode: contentReviewMode, identities: identities)
                .edit(command: command, capacityProfile: capacityProfile, eventID: eventID, now: now)
        }
    }
}

struct PostgresMessageWithdrawalStore: MessageWithdrawalStore {
    private let database: any Database
    init(database: any Database) { self.database = database }
    func withdraw(command: WithdrawMessageCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> MessageWithdrawalOutcome {
        try await database.transaction { transaction in
            try await PostgresMessageWithdrawalPersistence(transaction: transaction)
                .withdraw(command: command, capacityProfile: capacityProfile, eventID: eventID, now: now)
        }
    }
}

struct PostgresMessageReactionStore: MessageReactionStore {
    private let database: any Database
    init(database: any Database) { self.database = database }
    func change(command: ChangeMessageReactionCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> MessageReactionOutcome {
        try await database.transaction { transaction in
            try await PostgresMessageReactionPersistence(transaction: transaction)
                .change(command: command, capacityProfile: capacityProfile, eventID: eventID, now: now)
        }
    }
}
