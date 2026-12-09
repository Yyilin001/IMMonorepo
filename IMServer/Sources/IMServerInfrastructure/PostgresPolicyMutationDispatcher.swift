import IMActorContracts
import Crypto
import Foundation
import FluentKit
import IMCore
import IMServerApplication
import IMServerContracts
import SQLKit

/// Trusted server commands frozen before revocation. Request credentials and
/// transient receive times are excluded, so retries preserve the same identity.
package enum DurablePolicyMutation: Codable, Sendable {
    case social(SocialOperationCommand)
    case strangerPreference(AccountPreferenceCommand)
    case disable(DurableAccountDisableCommand)

    package func validate() throws {
        switch self {
        case .social: break // The command's initializer/decoder validates its scope.
        case .strangerPreference(let command):
            guard command.identity.kind == .strangerMessagePreference else {
                throw AccountPreferenceValidationError.invalidCommand
            }
        case .disable(let command): _ = try command.validatedCommand()
        }
    }

    package var scope: PolicyAuthorizationScope {
        get throws {
            switch self {
            case .social(let command): try .pair(command.actorUserID.requireUUID(), command.targetUserID.requireUUID())
            case .strangerPreference(let command): try .stranger(command.identity.accountID.requireUUID())
            case .disable(let command): .account(command.userID)
            }
        }
    }

    package var operationKey: String {
        switch self {
        case .social(let command): "social:" + command.identity.storageKey
        case .strangerPreference(let command): "preference:" + command.identity.storageKey
        case .disable(let command): "disable:" + command.operationID.uuidString.lowercased()
        }
    }

    package var fingerprint: Data {
        get throws {
            switch self {
            case .social(let command): try command.fingerprint.digest
            case .strangerPreference(let command): try command.fingerprint.digest
            case .disable(let command): Data(SHA256.hash(data: try Self.encoder().encode(command)))
            }
        }
    }

    package var json: String { get throws { String(decoding: try Self.encoder().encode(self), as: UTF8.self) } }

    private static func encoder() -> JSONEncoder {
        let encoder = ServerJSON.makeEncoder(); encoder.outputFormatting = [.sortedKeys]; return encoder
    }
}

package struct DurableAccountDisableCommand: Codable, Sendable {
    package let userID: UUID
    package let operationID: UUID
    package let reason: AccountDisableReason
    package let operatorPrincipal: String

    package init(command: AccountDisableCommand, operatorPrincipal: String) throws {
        userID = try command.userID.requireUUID(); operationID = command.operationID
        reason = command.reason; self.operatorPrincipal = operatorPrincipal
    }

    package func validatedCommand() throws -> AccountDisableCommand {
        guard DurableWorkOperatorReplayService.isValidPrincipal(operatorPrincipal) else {
            throw AccountDisableError.invalidOperatorPrincipal
        }
        return try .init(userID: .init(uuid: userID), operationID: operationID, reason: reason)
    }
}

extension PolicyAccountDisableReceipt {
    package init(_ outcome: AccountDisableOutcome) {
        switch outcome {
        case .disabled(let date): self.init(kind: .disabled, disabledAt: date)
        case .idempotent(let date): self.init(kind: .idempotent, disabledAt: date)
        case .alreadyDisabled(let date): self.init(kind: .alreadyDisabled, disabledAt: date)
        }
    }
    package var outcome: AccountDisableOutcome {
        switch kind {
        case .disabled: .disabled(disabledAt: disabledAt)
        case .idempotent: .idempotent(disabledAt: disabledAt)
        case .alreadyDisabled: .alreadyDisabled(disabledAt: disabledAt)
        }
    }
}

extension DurablePolicyMutation {
    init(wire: PolicyMutationCommand) throws {
        switch wire {
        case .social(let command): self = .social(command)
        case .strangerPreference(let command): self = .strangerPreference(command)
        case .disable(let wire):
            guard let reason = AccountDisableReason(rawValue: wire.reason) else {
                throw PolicyAuthorizationLifecycleError.invalidTarget
            }
            let command = try AccountDisableCommand(userID: .init(uuid: wire.userID), operationID: wire.operationID, reason: reason)
            self = .disable(try .init(command: command, operatorPrincipal: wire.operatorPrincipal))
        }
        try validate()
    }
    var wire: PolicyMutationCommand {
        switch self {
        case .social(let command): .social(command)
        case .strangerPreference(let command): .strangerPreference(command)
        case .disable(let command): .disable(.init(userID: command.userID, operationID: command.operationID,
            reason: command.reason.rawValue, operatorPrincipal: command.operatorPrincipal))
        }
    }
}

/// Runs existing domain validations and effects in the journal's transaction.
/// Projection delivery happens after commit through its durable outboxes.
package struct PostgresPolicyMutationDispatcher: Sendable {
    private let database: any Database
    private let delivery: any UserShardProjectionDelivering

    package init(database: any Database, projectionDelivery: any UserShardProjectionDelivering) {
        self.database = database; delivery = projectionDelivery
    }

    package func apply(context: PolicyMutationContext, change: PolicyAuthorizationChange) async throws -> Data {
        let mutation = try ServerJSON.decode(DurablePolicyMutation.self, from: Data(change.commandJSON.utf8))
        try mutation.validate()
        try context.require(scope: mutation.scope, operationKey: mutation.operationKey, fingerprint: mutation.fingerprint)
        guard let sql = context.transaction as? any SQLDatabase,
              let clock = try await sql.raw("SELECT clock_timestamp() AS value").first(decoding: Clock.self) else {
            throw PolicyAuthorizationLifecycleError.corruptPersistence
        }
        let result: PolicyMutationResult
        switch mutation {
        case .social(let command):
            let store = PostgresSocialRelationshipPersistence(database: database, projectionDelivery: delivery)
            result = .social(try await store.applyPolicyOperation(command, now: clock.value, context: context))
        case .strangerPreference(let command):
            let store = PostgresAccountPreferencePersistence(database: database, projectionDelivery: delivery)
            result = .preference(try await store.applyPolicyOperation(command, now: clock.value, context: context))
        case .disable(let frozen):
            let store = try PostgresAccountDisableMutation(operatorPrincipal: frozen.operatorPrincipal)
            result = .disable(.init(try await store.applyPolicyOperation(frozen.validatedCommand(), occurredAt: clock.value, context: context)))
        }
        return try ServerJSON.encode(result)
    }

    private struct Clock: Decodable { let value: Date }
}
