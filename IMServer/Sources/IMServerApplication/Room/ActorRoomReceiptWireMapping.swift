import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

public extension ActorRecordReadReceiptWire {
    init(_ value: AuthenticatedReadReceipt) throws {
        try self.init(roomID: value.roomID, actorUserID: value.actorUserID,
                      operationID: value.operationID,
                      readThroughRoomSequence: value.readThroughRoomSequence)
    }
    init(_ value: RecordReadReceiptCommand) throws {
        try self.init(roomID: value.roomID, actorUserID: value.actorUserID,
                      operationID: value.operationID,
                      readThroughRoomSequence: value.readThroughRoomSequence)
    }
    func authenticatedValue() -> AuthenticatedReadReceipt {
        .init(roomID: roomID, actorUserID: actorUserID, operationID: operationID,
              readThroughRoomSequence: readThroughRoomSequence)
    }
    func commandValue() throws -> RecordReadReceiptCommand {
        try .init(roomID: roomID, actorUserID: actorUserID, operationID: operationID,
                  readThroughRoomSequence: readThroughRoomSequence)
    }
}

public extension ActorReadReceiptWire {
    init(_ value: ReadReceipt) {
        self.init(roomID: value.roomID, userID: value.userID,
                  readThroughRoomSequence: value.readThroughRoomSequence,
                  recordedAt: value.recordedAt)
    }
    func domainValue() throws -> ReadReceipt {
        guard recordedAt.timeIntervalSince1970.isFinite else {
            throw ActorRoomReceiptWireError.invalidResult
        }
        return try .init(roomID: roomID, userID: userID,
                         readThroughRoomSequence: readThroughRoomSequence, recordedAt: recordedAt)
    }
}

public extension ActorRecordReadReceiptResultWire {
    init(_ value: ReadReceiptOutcome) {
        switch value {
        case .recorded(let receipt): self = .recorded(.init(receipt))
        case .idempotent(let receipt): self = .idempotent(.init(receipt))
        case .idempotencyConflict: self = .idempotencyConflict
        }
    }
    func domainValue() throws -> ReadReceiptOutcome {
        switch self {
        case .recorded(let receipt): return .recorded(try receipt.domainValue())
        case .idempotent(let receipt): return .idempotent(try receipt.domainValue())
        case .idempotencyConflict: return .idempotencyConflict
        }
    }
}

public extension ActorReadReceiptReaderWire {
    init(_ value: ReadReceiptReader) {
        self.init(userID: value.userID)
    }
    func domainValue() throws -> ReadReceiptReader {
        .init(userID: userID)
    }
}

public extension ActorReadReceiptReadersPageWire {
    init(_ value: ReadReceiptReadersPage) {
        self.init(roomID: value.roomID, messageID: value.messageID,
                  readers: value.readers.map(ActorReadReceiptReaderWire.init),
                  nextCursor: value.nextCursor)
    }
    func domainValue() throws -> ReadReceiptReadersPage {
        guard readers.count <= 100 else { throw ActorRoomReceiptWireError.invalidResult }
        return try .init(roomID: roomID, messageID: messageID,
                         readers: readers.map { try $0.domainValue() }, nextCursor: nextCursor)
    }
}

public extension ActorReadReceiptStoreErrorWire {
    init(_ value: ReadReceiptStoreError) {
        switch value {
        case .ownerChanged: self = .ownerChanged
        case .roomNotFound: self = .roomNotFound
        case .messageNotFound: self = .messageNotFound
        case .actorNotMember: self = .actorNotMember
        case .roomSequenceNotFound: self = .roomSequenceNotFound
        case .invalidRequest: self = .invalidRequest
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }
    func domainValue() -> ReadReceiptStoreError {
        switch self {
        case .ownerChanged: .ownerChanged
        case .roomNotFound: .roomNotFound
        case .messageNotFound: .messageNotFound
        case .actorNotMember: .actorNotMember
        case .roomSequenceNotFound: .roomSequenceNotFound
        case .invalidRequest: .invalidRequest
        case .corruptPersistenceState: .corruptPersistenceState
        }
    }
}

public extension ActorReadReceiptBatchItemResultWire {
    init(_ value: ReadReceiptRecordResult) {
        switch value {
        case .success(let outcome): self = .success(.init(outcome))
        case .failure(let error): self = .failure(.init(error))
        }
    }
    func domainValue() throws -> ReadReceiptRecordResult {
        switch self {
        case .success(let outcome): return .success(try outcome.domainValue())
        case .failure(let error): return .failure(error.domainValue())
        }
    }
}

public extension ActorReadReceiptRecordBatchWire {
    /// 执行器在本地记录接收时间，绝不以线路传入的时间戳为权威。
    func recordRequests(now: Date) throws -> [ReadReceiptRecordRequest] {
        guard now.timeIntervalSince1970.isFinite else { throw ActorRoomReceiptWireError.invalidRequest }
        return try requests.map { try .init(command: $0.commandValue(), now: now) }
    }
}

public extension ActorReadReceiptRecordBatchResultWire {
    init(_ values: [ReadReceiptRecordResult], expectedCount: Int) throws {
        guard (1...128).contains(expectedCount), values.count == expectedCount else {
            throw ActorRoomReceiptWireError.invalidResult
        }
        self.init(results: values.map(ActorReadReceiptBatchItemResultWire.init))
    }
    func domainValue(expectedCount: Int) throws -> [ReadReceiptRecordResult] {
        guard (1...128).contains(expectedCount), results.count == expectedCount else {
            throw ActorRoomReceiptWireError.invalidResult
        }
        return try results.map { try $0.domainValue() }
    }
}

public enum ActorRoomReceiptDomainFailure: Error, Equatable, Sendable {
    case store(ReadReceiptStoreError)
    case serverBusy
}

public extension ActorRoomReceiptFailureWire {
    init(_ value: ReadReceiptStoreError) { self = .store(.init(value)) }
    init(_ value: RoomReceiptAdmissionError) { self = .serverBusy }
    func domainValue() -> ActorRoomReceiptDomainFailure {
        switch self {
        case .store(let error): .store(error.domainValue())
        case .serverBusy: .serverBusy
        }
    }
}

public extension ActorReadReceiptCandidatePageWire {
    init(_ value: GroupReadReceiptReaderCandidatePage) {
        self.init(roomID: value.roomID, messageID: value.messageID,
            candidates: value.candidates.map {
                .init(userID: $0.userID, readThroughRoomSequence: $0.readThroughRoomSequence)
            }, nextCursor: value.nextCursor)
    }
    func domainValue() throws -> GroupReadReceiptReaderCandidatePage {
        guard candidates.count <= 100,
              Set(candidates.map(\.userID)).count == candidates.count,
              candidates.allSatisfy({ $0.readThroughRoomSequence <= UInt64(Int64.max) }) else {
            throw ActorRoomReceiptWireError.invalidResult
        }
        return .init(roomID: roomID, messageID: messageID,
            candidates: candidates.map { .init(userID: $0.userID,
                readThroughRoomSequence: $0.readThroughRoomSequence) }, nextCursor: nextCursor)
    }
}
