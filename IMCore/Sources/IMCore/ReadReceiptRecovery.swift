import Foundation

extension RecordReadReceiptCommand {
    public var identity: OperationIdentity {
        get throws { try .init(accountID:actorUserID,scope:.room(roomID),operation:.readReceipt(operationID)) }
    }
    public var fingerprint: OperationFingerprint {
        get throws { try .init(kind:.readReceipt,fields:[.init("actor",.text(actorUserID.rawValue)),.init("room",.text(roomID.rawValue)),.init("operation",.text(operationID.rawValue)),.init("readThroughRoomSequence",.unsigned(readThroughRoomSequence))]) }
    }
    private enum RecoveryCodingKeys:String,CodingKey { case roomID,actorUserID,operationID,readThroughRoomSequence }
    public init(from decoder:any Decoder) throws {
        let c = try decoder.container(keyedBy:RecoveryCodingKeys.self)
        try self.init(roomID:c.decode(RoomID.self,forKey:.roomID),actorUserID:c.decode(UserID.self,forKey:.actorUserID),operationID:c.decode(ReadReceiptOperationID.self,forKey:.operationID),readThroughRoomSequence:c.decode(UInt64.self,forKey:.readThroughRoomSequence))
    }
}

/// Monotonic recovery has no ordinary first-submission deadline or close action.
public struct ReadReceiptRecoveryRequest:Equatable,Codable,Sendable {
    public let command:RecordReadReceiptCommand
    public init(command:RecordReadReceiptCommand) { self.command = command }
}
public enum ReadReceiptRecoveryRejection:Equatable,Codable,Sendable {
    case roomNotFound, permissionDenied, invalidWatermark
}
/// An immutable original operation result. This is distinct from a current-watermark proof.
public struct ReadReceiptOperationReceipt:Equatable,Codable,Sendable {
    public let command:RecordReadReceiptCommand
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let receipt:ReadReceipt
    public init(command:RecordReadReceiptCommand,receipt:ReadReceipt) throws {
        try validateReadProof(command:command,receipt:receipt)
        self.command = command; self.identity = try command.identity;self.fingerprint = try command.fingerprint;self.receipt = receipt
    }
    public func validates(_ command:RecordReadReceiptCommand) -> Bool { self.command == command }
    private enum CodingKeys:String,CodingKey { case command,identity,fingerprint,receipt }
    public init(from decoder:any Decoder) throws {
        let c = try decoder.container(keyedBy:CodingKeys.self)
        try self.init(command:c.decode(RecordReadReceiptCommand.self,forKey:.command),receipt:c.decode(ReadReceipt.self,forKey:.receipt))
        guard try c.decode(OperationIdentity.self,forKey:.identity) == identity,try c.decode(OperationFingerprint.self,forKey:.fingerprint) == fingerprint else { throw ReadReceiptRecoveryValidationError.invalidProof }
    }
}
/// Proves this frozen intent's watermark is already satisfied. It does not prove its operation ID was submitted.
public struct ReadReceiptWatermarkProof:Equatable,Codable,Sendable {
    public let command:RecordReadReceiptCommand
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let watermark:ReadReceipt
    public init(command:RecordReadReceiptCommand,watermark:ReadReceipt) throws {
        try validateReadProof(command:command,receipt:watermark)
        self.command = command;self.identity = try command.identity;self.fingerprint = try command.fingerprint;self.watermark = watermark
    }
    public func validates(_ command:RecordReadReceiptCommand) -> Bool { self.command == command }
    private enum CodingKeys:String,CodingKey { case command,identity,fingerprint,watermark }
    public init(from decoder:any Decoder) throws {
        let c = try decoder.container(keyedBy:CodingKeys.self)
        try self.init(command:c.decode(RecordReadReceiptCommand.self,forKey:.command),watermark:c.decode(ReadReceipt.self,forKey:.watermark))
        guard try c.decode(OperationIdentity.self,forKey:.identity) == identity,try c.decode(OperationFingerprint.self,forKey:.fingerprint) == fingerprint else { throw ReadReceiptRecoveryValidationError.invalidProof }
    }
}
public enum ReadReceiptRecoveryResult:Equatable,Codable,Sendable {
    case originalReceipt(ReadReceiptOperationReceipt)
    case watermarkProof(ReadReceiptWatermarkProof)
    case unresolved
    case fingerprintConflict
    /// Current authority is unavailable; this does not determine whether the original operation executed.
    case currentUnavailable(ReadReceiptRecoveryRejection)
}
public enum ReadReceiptRecoveryValidationError:Error,Equatable,Sendable { case invalidProof }
private func validateReadProof(command:RecordReadReceiptCommand,receipt:ReadReceipt) throws {
    guard receipt.roomID == command.roomID,receipt.userID == command.actorUserID,
          receipt.readThroughRoomSequence >= command.readThroughRoomSequence,
          receipt.readThroughRoomSequence <= UInt64(Int64.max),
          receipt.recordedAt.timeIntervalSince1970.isFinite,
          Int64(exactly:(receipt.recordedAt.timeIntervalSince1970*1000).rounded(.towardZero)) != nil else { throw ReadReceiptRecoveryValidationError.invalidProof }
}

extension ReadReceipt {
    private enum ReceiptCodingKeys:String,CodingKey { case roomID,userID,readThroughRoomSequence,recordedAt }
    public init(from decoder:any Decoder) throws {
        let c = try decoder.container(keyedBy:ReceiptCodingKeys.self)
        try self.init(roomID:c.decode(RoomID.self,forKey:.roomID),userID:c.decode(UserID.self,forKey:.userID),readThroughRoomSequence:c.decode(UInt64.self,forKey:.readThroughRoomSequence),recordedAt:c.decode(Date.self,forKey:.recordedAt))
    }
}
