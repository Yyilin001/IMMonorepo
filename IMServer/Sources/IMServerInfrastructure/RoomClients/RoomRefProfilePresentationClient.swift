import IMServerApplication
import Foundation
import IMActorContracts
import IMActorRuntime
import IMCore

/// 联系人别名仍保存在用户存储中；只有房间范围内的昵称操作
/// 会通过已认证的房间能力。
public struct RoomRefProfilePresentationClient: ProfilePresentationManaging {
    private let aliases: any ProfilePresentationManaging
    private let caller: RoomRefUserCaller

    public init(aliases: any ProfilePresentationManaging, directory: RoomCoreCommands,
                callTimeout: Duration = .seconds(10)) {
        self.aliases = aliases
        self.caller = .init(directory: directory, timeout: callTimeout)
    }

    init(aliases: any ProfilePresentationManaging, caller: RoomRefUserCaller) {
        self.aliases = aliases
        self.caller = caller
    }

    public func contactAliases(ownerUserID: UserID, afterTargetUserID: UserID?, limit: Int) async throws -> ContactAliasPage {
        try await aliases.contactAliases(ownerUserID: ownerUserID,
            afterTargetUserID: afterTargetUserID, limit: limit)
    }

    public func contactAliasSnapshot(ownerUserID:UserID,targetUserID:UserID) async throws -> ContactAliasSnapshot {
        try await aliases.contactAliasSnapshot(ownerUserID:ownerUserID,targetUserID:targetUserID)
    }
    public func updateContactAlias(_ command:ContactAliasUpdateCommand) async throws -> ContactAliasUpdateReceipt {
        try await aliases.updateContactAlias(command)
    }
    public func recoverContactAlias(_ request:ContactAliasRecoveryRequest) async throws -> ContactAliasRecoveryResult {
        try await aliases.recoverContactAlias(request)
    }

    public func groupNicknames(actorUserID: UserID, roomID: RoomID,
                               afterUserID: UserID?, limit: Int) async throws -> GroupNicknamePage {
        let query = ActorGroupNicknamesQueryWire(roomID: roomID,
            actorUserID: actorUserID, afterUserID: afterUserID, limit: limit)
        try query.validateForDomain()
        guard case .administration(let result) = try await caller.call(
            .administrationQuery(.groupNicknames(query)), actor: actorUserID) else {
            throw ProfilePresentationError.corruptPersistenceState
        }
        switch result {
        case .groupNicknames(let value):
            let page = try value.domain()
            guard page.values.allSatisfy({ $0.roomID == roomID }) else {
                throw ProfilePresentationError.corruptPersistenceState
            }
            return page
        case .failure(let failure): throw try failure.domainError()
        default: throw ProfilePresentationError.corruptPersistenceState
        }
    }

    public func ownGroupNicknameSnapshot(actorUserID:UserID,roomID:RoomID) async throws -> GroupNicknameSnapshot {
        let result=try await invoke(.administrationQuery(.ownGroupNickname(.init(roomID:roomID,actorUserID:actorUserID))),actor:actorUserID)
        guard case .ownGroupNickname(let value)=result,value.actorUserID==actorUserID,value.roomID==roomID else { throw RoomCallFailure.outcomeUnknown };return value
    }
    public func updateOwnGroupNickname(_ command:GroupNicknameUpdateCommand) async throws -> GroupNicknameUpdateReceipt {
        let result=try await invoke(.administration(.groupNickname(.init(command:command))),actor:command.actorUserID)
        guard case .groupNickname(let receipt)=result,receipt.validates(command) else { throw RoomCallFailure.outcomeUnknown };return receipt
    }
    public func recoverGroupNickname(_ request:GroupNicknameRecoveryRequest) async throws -> GroupNicknameRecoveryResult {
        let result=try await invoke(.administration(.groupNicknameRecovery(request)),actor:request.actorUserID)
        guard case .groupNicknameRecovery(let recovery)=result else { throw RoomCallFailure.outcomeUnknown }
        if case .receipt(let receipt)=recovery { guard receipt.identity==request.identity,receipt.fingerprint==request.fingerprint else { throw RoomCallFailure.outcomeUnknown } }
        guard request.action != .closeIfAbsent || recovery != .unresolved else { throw RoomCallFailure.outcomeUnknown };return recovery
    }
    private func invoke(_ request:RoomRequest,actor:UserID) async throws -> RoomAdministrationResult {
        guard case .administration(let result)=try await caller.call(request,actor:actor) else { throw RoomCallFailure.outcomeUnknown }
        if case .failure(let failure)=result { throw try failure.domainError() };return result
    }
}
