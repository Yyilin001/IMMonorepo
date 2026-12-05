import FluentKit
import Foundation
import IMCore
import IMActorContracts
@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure

/// Explicit composition for scalar persistence tests. Uses the real Policy
/// Owner and activation boundary; does not give raw stores an authorization default.
struct PolicyAuthorizedTestWriteStore: RoomWriteStore {
    let database: any Database
    let controlDatabase: any Database
    let store: PostgresRoomWriteStore
    let shardID: String
    let epoch: Int64
    var activationToken: RoomActivationToken? = nil
    var activationScope: RoomActivationWriteScope? = nil
    var policyOwners: PostgresPolicyOwnerDirectory? = nil

    func accept(command: consuming SendMessageCommand, capacityProfile: CapacityProfile,
                identifiers: AcceptanceIdentifiers, now: Date) async throws -> SendMessageOutcome {
        let command = command
        if let activationToken = try activationToken ?? activationScope?.token(for: command.roomID.uuidValue!) {
            return try await accept(command: command, capacityProfile: capacityProfile,
                identifiers: identifiers, now: now, token: activationToken)
        }
        return try await withRoomActivation(database: database, roomID: command.roomID,
                                           shardID: shardID, epoch: epoch) { token in
            try await accept(command: command, capacityProfile: capacityProfile,
                identifiers: identifiers, now: now, token: token)
        }
    }

    /// The caller owns this native activation. Policy execution does not
    /// create or retire a second physical room instance.
    private func accept(command: SendMessageCommand, capacityProfile: CapacityProfile,
                        identifiers: AcceptanceIdentifiers, now: Date,
                        token: RoomActivationToken) async throws -> SendMessageOutcome {
            let owners = policyOwners ?? PostgresPolicyOwnerDirectory(journal: .init(database: controlDatabase),
                dispatcher: .init(database: controlDatabase,
                    projectionDelivery: DiscardingUserShardProjectionDelivery()))
            let directory = PostgresRoomPolicyAuthorizationDirectory(database: database,
                endpoint: "scalar-persistence-test", maximumRooms: 1,
                currentLoader: { _, sender, recipient, replied in
                    let scopes: [PolicyAuthorizationScope] = recipient.map {
                        [.account(sender), .account($0), .pair(sender, $0)]
                    } ?? [.account(sender)]
                    var snapshots = try await owners.registrationSnapshots(scopes: scopes)
                    if let recipient {
                        guard let relationship = snapshots.first(where: {
                            $0.scope.key == PolicyAuthorizationScope.pair(sender, recipient).key
                        }), case .pair(let social) = relationship.facts else {
                            throw PolicyAuthorizationLifecycleError.invalidTarget
                        }
                        let ordinary = snapshots.filter {
                            guard case .account(let account) = $0.facts else { return false }
                            return account.specialKind == nil
                        }.count == 2
                        if !social.isFriend && !(replied && ordinary) {
                            snapshots += try await owners.registrationSnapshots(scopes: [.stranger(recipient)])
                        }
                        return try .direct(pair: .init(sender: sender, recipient: recipient),
                            snapshots: snapshots, recipientReplyConfirmed: replied)
                    }
                    return try .account(sender: sender, snapshots: snapshots)
                })
            do {
                let runtime = try await directory.registry(token: token)
                    .runtime(sender: command.senderUserID.uuidValue!, token: token)
                let scoped = store.usingControlDatabase(controlDatabase)
                    .usingActivationScope(try .init(tokens: [token]))
                let result = try await runtime.execute(command: command, callerDeadline: .now + .seconds(10)) { execution in
                    try await scoped.usingPolicyExecution(execution).accept(command: command,
                        capacityProfile: capacityProfile, identifiers: identifiers, now: now)
                }
                await directory.shutdown()
                if policyOwners == nil { await owners.shutdown() }
                return result
            } catch {
                await directory.shutdown()
                if policyOwners == nil { await owners.shutdown() }
                throw error
            }
    }
}

/// Forward target fixtures use the production authorization service and the
/// target room's activation, including media retries and terminal recovery.
extension PolicyAuthorizedTestWriteStore: ForwardExportImporting {
    func importForwardExport(_ export: ForwardExport, capacityProfile: CapacityProfile,
        limits: MessageCommandLimits, identifiers: AcceptanceIdentifiers,
        now: Date) async throws -> ForwardImportOutcome {
        @Sendable func execute(_ token: RoomActivationToken) async throws -> ForwardImportOutcome {
            let owners = policyOwners ?? PostgresPolicyOwnerDirectory(journal: .init(database: controlDatabase),
                dispatcher: .init(database: controlDatabase,
                    projectionDelivery: DiscardingUserShardProjectionDelivery()))
            let policies = RoomPolicyAuthorizationService(roomDatabase: database,
                policyOwners: owners, endpoint: "forward-persistence-test", maximumRooms: 1)
            let write = store.usingControlDatabase(controlDatabase).usingPolicyAuthorizations(policies)
            do {
                let result = try await write.importForwardExport(export, activationToken: token,
                    capacityProfile: capacityProfile, limits: limits, identifiers: identifiers, now: now)
                await policies.shutdown()
                if policyOwners == nil { await owners.shutdown() }
                return result
            } catch {
                await policies.shutdown()
                if policyOwners == nil { await owners.shutdown() }
                throw error
            }
        }
        if let token = try activationToken ?? activationScope?.token(for: export.intent.targetRoomID) {
            return try await execute(token)
        }
        return try await withRoomActivation(database: database, roomID: .init(uuid: export.intent.targetRoomID),
            shardID: shardID, epoch: epoch) { token in try await execute(token) }
    }
}
