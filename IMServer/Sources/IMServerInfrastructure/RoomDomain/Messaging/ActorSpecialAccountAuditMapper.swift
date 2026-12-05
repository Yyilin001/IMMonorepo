import IMServerApplication
import IMServerContracts
import IMActorContracts
import IMCore

public extension ActorSpecialAccountMessageWire {
    init(_ value: TrustedSpecialAccountMessage) {
        self.init(stableAccountKey: value.stableAccountKey,
                  servicePrincipal: value.servicePrincipal, operatorID: value.operatorID,
                  operationID: value.operationID, requestFingerprint: value.requestFingerprint,
                  firstSubmissionDeadlineMilliseconds: value.firstSubmissionDeadlineMilliseconds,
                  customerUserID: value.customerUserID, text: value.text, media: value.media,
                  mentions: value.mentions.map(ActorMentionTargetWire.init),
                  entities: value.entities, replyTo: value.replyTo)
    }

    func toDomain() throws -> TrustedSpecialAccountMessage {
        let value = try TrustedSpecialAccountMessage(
            stableAccountKey: stableAccountKey, servicePrincipal: servicePrincipal,
            operatorID: operatorID, operationID: operationID,
            requestFingerprint: requestFingerprint, firstSubmissionDeadlineMilliseconds: firstSubmissionDeadlineMilliseconds, customerUserID: customerUserID,
            text: text, media: media, mentions: mentions.map { $0.toDomain() },
            entities: entities, replyTo: replyTo)
        guard value.stableAccountKey == stableAccountKey,
              value.servicePrincipal == servicePrincipal,
              value.requestFingerprint == requestFingerprint
        else { throw SpecialAccountMessagingError.invalidRequest }
        // 可信请求构造器检查主体元数据；这里还会检查完整内容。
        try RichMessageContent.validate(text: text, entities: entities)
        return value
    }
}

public extension ActorResolvedSpecialAccountWire {
    init(_ value: ResolvedSpecialAccount) {
        self.init(userID: value.userID, stableKey: value.stableKey, kind: value.kind)
    }

    func toDomain() -> ResolvedSpecialAccount {
        .init(userID: userID, stableKey: stableKey, kind: kind)
    }
}

public extension ActorSpecialAccountAuditWire {
    init(request: TrustedSpecialAccountMessage, account: ResolvedSpecialAccount,
         roomID: RoomID, outcome: SendMessageOutcome) {
        self.init(request: .init(request), account: .init(account), roomID: roomID,
                  outcome: .init(outcome))
    }

    func toDomain() throws -> (request: TrustedSpecialAccountMessage,
                               account: ResolvedSpecialAccount, roomID: RoomID,
                               outcome: SendMessageOutcome) {
        let sendOutcome = try outcome.toDomain()
        let trustedRequest = try request.toDomain()
        guard let receipt = sendOutcome.acceptanceReceipt,
              receipt.roomID == roomID,
              receipt.senderUserID == account.userID,
              receipt.clientMessageID == trustedRequest.operationID,
              account.stableKey == trustedRequest.stableAccountKey else {
            throw SpecialAccountMessagingError.invalidRequest
        }
        return (trustedRequest, account.toDomain(), roomID, sendOutcome)
    }
}
