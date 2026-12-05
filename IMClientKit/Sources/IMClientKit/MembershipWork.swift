import Foundation
import GRDB
import IMCore

public enum MembershipAdmissionError:Error,Sendable { case confirmationRequired }
public enum MembershipPreparationState:String,Sendable { case ready,paused,cancelled,frozen }
public struct MembershipPending:Equatable,Sendable {
    public let id:UUID
    public let intent:MembershipIntent
    public let command:MembershipOperationCommand?
    public let work:OperationWork?
    public let preparationState:MembershipPreparationState
    public let preparationAttempts:Int
    public let nextPreparationAt:Date
    public let confirmationActivationID:UUID
    public let preparationCode:String?
    public var confirmationRequired:Bool { preparationState == .paused }
}
extension GRDBLocalSyncStore {
    static func membershipOrderingKey(_ intent:MembershipIntent) throws -> String {
        "membership:"+String(decoding:try JSONEncoder().encode([intent.actorUserID.rawValue,intent.roomID.rawValue]),as:UTF8.self)
    }
    func enqueueMembership(_ intent:MembershipIntent,activationID:UUID,now:Date=Date(),limits:OperationWorkLimits = .init()) throws -> UUID {
        let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        let bytes=try encoder.encode(intent),identity=try intent.identity,key=try Self.membershipOrderingKey(intent),time=try Self.commandRetryTimestamp(now)
        guard bytes.count<=4_096,Double(intent.confirmedUntilMilliseconds)/1_000>time,
            Double(intent.confirmedUntilMilliseconds)/1_000-time<=120.001 else { throw MembershipOperationValidationError.invalidIntent }
        return try databasePool.write { db in
            guard try String.fetchOne(db,sql:"SELECT user_id FROM local_installation WHERE singleton=1")==intent.actorUserID.rawValue else { throw OperationWorkError.accountMismatch }
            if let row=try Row.fetchOne(db,sql:"SELECT * FROM membership_intents WHERE identity_key=?",arguments:[identity.storageKey]) {
                let existing=try Self.decodeMembership(row,db:db)
                guard existing.intent==intent else { throw OperationWorkError.identityConflict };return existing.id
            }
            guard try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM membership_intents i LEFT JOIN operation_work w USING(work_id) WHERE i.ordering_key=? AND i.preparation_state<>'cancelled' AND (i.work_id IS NULL OR w.scheduling_state<>'finished'))",arguments:[key])==false else { throw MembershipAdmissionError.confirmationRequired }
            try Self.requireOperationCapacity(adding:Self.membershipWorkReservation,limits:limits,db:db)
            let id=UUID()
            try db.execute(sql:"INSERT INTO membership_intents(intent_id,identity_key,account_id,room_id,target_user_id,ordering_key,intent,payload_bytes,confirmation_activation_id,preparation_state,preparation_next_at) VALUES(?,?,?,?,?,?,?,?,?,'ready',?)",arguments:[id.uuidString,identity.storageKey,intent.actorUserID.rawValue,intent.roomID.rawValue,intent.targetUserID.rawValue,key,bytes,Self.membershipWorkReservation,activationID.uuidString,time])
            return id
        }
    }
    static func decodeMembership(_ row:Row,db:Database) throws -> MembershipPending {
        guard let id=UUID(uuidString:row["intent_id"]),let activation=UUID(uuidString:row["confirmation_activation_id"]),
            let state=MembershipPreparationState(rawValue:row["preparation_state"]) else { throw OperationWorkError.invalidRecord }
        let intent=try JSONDecoder().decode(MembershipIntent.self,from:row["intent"])
        guard try intent.identity.storageKey==row["identity_key"] as String,intent.actorUserID.rawValue==row["account_id"] as String,
            intent.roomID.rawValue==row["room_id"] as String,intent.targetUserID.rawValue==row["target_user_id"] as String,
            try membershipOrderingKey(intent)==row["ordering_key"] as String else { throw OperationWorkError.identityConflict }
        let command=try (row["command"] as Data?).map { try JSONDecoder().decode(MembershipOperationCommand.self,from:$0) }
        let work=try (row["work_id"] as String?).map { value -> OperationWork in
            guard let id=UUID(uuidString:value) else { throw OperationWorkError.invalidRecord };return try requireOperationWork(id,db:db)
        }
        if let command,let work { guard command.intent==intent,try command.identity==work.identity,try command.fingerprint==work.fingerprint else { throw OperationWorkError.identityConflict } }
        let attempts:Int=row["preparation_attempts"]
        guard (0...5).contains(attempts),(command != nil)==(work != nil),(work != nil)==(state == .frozen) else { throw OperationWorkError.invalidRecord }
        return .init(id:id,intent:intent,command:command,work:work,preparationState:state,preparationAttempts:attempts,nextPreparationAt:Date(timeIntervalSince1970:row["preparation_next_at"]),confirmationActivationID:activation,preparationCode:row["last_preparation_code"])
    }
    func membershipPending(id:UUID) throws -> MembershipPending {
        try databasePool.read { db in guard let row=try Row.fetchOne(db,sql:"SELECT * FROM membership_intents WHERE intent_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord };return try Self.decodeMembership(row,db:db) }
    }
    func beginMembershipPreparation(now:Date=Date()) throws -> MembershipPending? {
        try beginRoomDraftPreparation(in: .membership, now: now, decode: Self.decodeMembership) { $0.intent.confirmedUntilMilliseconds }
    }
    func freezeMembership(id:UUID,admission:MembershipAdmission,now:Date=Date(),limits:OperationWorkLimits = .init()) throws -> UUID? {
        try databasePool.write { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT * FROM membership_intents WHERE intent_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let pending=try Self.decodeMembership(row,db:db)
            guard pending.preparationState == .ready,pending.work==nil else { return nil }
            let command=try MembershipOperationCommand(intent:pending.intent,admission:admission),encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
            let bytes=try encoder.encode(command)
            guard bytes.count<=4_096 else { throw OperationWorkError.invalidRecord }
            let workID=UUID()
            _ = try Self.insertOperationWork(.init(id:workID,intentID:id,identity:command.identity,fingerprint:command.fingerprint,orderingKey:row["ordering_key"],payloadBytes:Self.membershipWorkReservation,admissionDeadline:Date(timeIntervalSince1970:Double(admission.expiresAtMilliseconds)/1_000)),now:now,limits:limits,db:db)
            try db.execute(sql:"UPDATE membership_intents SET command=?,work_id=?,preparation_state='frozen' WHERE intent_id=?",arguments:[bytes,workID.uuidString,id.uuidString])
            return workID
        }
    }
    func membershipCommand(workID:UUID) throws -> MembershipOperationCommand {
        try databasePool.read { db in guard let row=try Row.fetchOne(db,sql:"SELECT * FROM membership_intents WHERE work_id=?",arguments:[workID.uuidString]),let command=try Self.decodeMembership(row,db:db).command else { throw OperationWorkError.invalidRecord };return command }
    }
    func completeMembership(_ receipt:MembershipReceipt,command:MembershipOperationCommand,now:Date=Date()) throws {
        guard receipt.validates(command:command) else { throw MembershipOperationValidationError.invalidReceipt }
        let state:OperationExecutionState
        switch receipt.outcome { case .changed:state = .committed;case .closed:state = .closed;case .rejected(.membershipChanged):state = .conflicted;case .rejected:state = .rejected }
        try completeOperationWork(.init(identity:receipt.identity,fingerprint:receipt.fingerprint,state:state,receipt:receipt),now:now)
    }
    func replaceMembershipDraft(id:UUID,intent:MembershipIntent,activationID:UUID,now:Date) throws -> UUID {
        let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        let bytes=try encoder.encode(intent),identity=try intent.identity,key=try Self.membershipOrderingKey(intent),time=try Self.commandRetryTimestamp(now)
        guard bytes.count<=4096,Double(intent.confirmedUntilMilliseconds)/1000>time,Double(intent.confirmedUntilMilliseconds)/1000-time<=120.001 else { throw MembershipOperationValidationError.invalidIntent }
        return try databasePool.write { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT * FROM membership_intents WHERE intent_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let previous=try Self.decodeMembership(row,db:db)
            guard previous.work==nil,previous.preparationState == .paused,previous.intent.actorUserID==intent.actorUserID,previous.intent.targetUserID==intent.targetUserID,previous.intent.roomID==intent.roomID,previous.intent.action==intent.action else { throw OperationWorkError.invalidTransition }
            try Self.requireOperationCapacity(adding:Self.membershipWorkReservation,excludingIntent:id,limits:.init(),db:db)
            let replacement=UUID()
            try db.execute(sql:"UPDATE membership_intents SET preparation_state='cancelled' WHERE intent_id=?",arguments:[id.uuidString])
            try db.execute(sql:"INSERT INTO membership_intents(intent_id,identity_key,account_id,room_id,target_user_id,ordering_key,intent,payload_bytes,confirmation_activation_id,preparation_state,preparation_next_at) VALUES(?,?,?,?,?,?,?,?,?,'ready',?)",arguments:[replacement.uuidString,identity.storageKey,intent.actorUserID.rawValue,intent.roomID.rawValue,intent.targetUserID.rawValue,key,bytes,Self.membershipWorkReservation,activationID.uuidString,max(previous.nextPreparationAt.timeIntervalSince1970,time)])
            return replacement
        }
    }
    func discardMembershipDraft(id:UUID,accountID:UserID) throws {
        try databasePool.write { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT * FROM membership_intents WHERE intent_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let pending=try Self.decodeMembership(row,db:db)
            guard pending.intent.actorUserID==accountID,pending.work==nil else { throw OperationWorkError.invalidTransition }
            try db.execute(sql:"UPDATE membership_intents SET preparation_state='cancelled' WHERE intent_id=?",arguments:[id.uuidString])
        }
    }
}

extension GRDBLocalSyncStore {
    public nonisolated func membershipUpdates(roomID:RoomID) -> AsyncThrowingStream<[MembershipPending],any Error> {
        return databasePool.values { db in
            try Row.fetchAll(db,sql:"SELECT i.* FROM membership_intents i LEFT JOIN operation_work w USING(work_id) WHERE i.room_id=? AND i.preparation_state<>'cancelled' ORDER BY CASE WHEN w.scheduling_state='finished' THEN 1 ELSE 0 END,i.local_sequence DESC LIMIT 2200",arguments:[roomID.rawValue]).map { try Self.decodeMembership($0,db:db) }
        }
    }
}
