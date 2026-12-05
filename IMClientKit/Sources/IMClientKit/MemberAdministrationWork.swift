import Foundation
import GRDB
import IMCore

public enum MemberAdministrationAdmissionError:Error,Sendable { case confirmationRequired }
public enum MemberAdministrationPreparationState:String,Sendable { case ready,paused,cancelled,frozen }
public struct MemberAdministrationPending:Equatable,Sendable {
    public let id:UUID
    public let intent:MemberAdministrationIntent
    public let command:MemberAdministrationCommand?
    public let work:OperationWork?
    public let preparationState:MemberAdministrationPreparationState
    public let preparationAttempts:Int
    public let nextPreparationAt:Date
    public let confirmationActivationID:UUID
    public let preparationCode:String?
    public var confirmationRequired:Bool { preparationState == .paused }
}
extension GRDBLocalSyncStore {
    static let memberAdministrationReservation:Int64=2*4_096+65_536
    static let memberAdministrationWorkSchemaSQL="""
        CREATE TABLE member_administration_intents (
            local_sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            intent_id TEXT NOT NULL UNIQUE,identity_key TEXT NOT NULL UNIQUE,
            account_id TEXT NOT NULL,room_id TEXT NOT NULL,target_user_id TEXT NOT NULL,ordering_key TEXT NOT NULL,
            intent BLOB NOT NULL CHECK(length(intent)<=4096),command BLOB CHECK(length(command)<=4096),
            work_id TEXT UNIQUE REFERENCES operation_work(work_id) ON DELETE RESTRICT,
            payload_bytes INTEGER NOT NULL CHECK(payload_bytes=73728),confirmation_activation_id TEXT NOT NULL,
            preparation_state TEXT NOT NULL CHECK(preparation_state IN ('ready','paused','cancelled','frozen')),
            preparation_attempts INTEGER NOT NULL DEFAULT 0 CHECK(preparation_attempts BETWEEN 0 AND 5),
            preparation_next_at REAL NOT NULL,preparation_deadline REAL,last_preparation_code TEXT,
            CHECK((work_id IS NOT NULL)=(command IS NOT NULL)),CHECK((work_id IS NOT NULL)=(preparation_state='frozen'))
        );
        CREATE INDEX member_administration_ready ON member_administration_intents(preparation_next_at,local_sequence) WHERE preparation_state='ready';
        CREATE INDEX member_administration_order ON member_administration_intents(ordering_key,local_sequence);
        """
    static func memberAdministrationOrderingKey(_ intent:MemberAdministrationIntent) throws -> String {
        "member-admin:"+String(decoding:try JSONEncoder().encode([intent.actorUserID.rawValue,intent.roomID.rawValue,intent.targetUserID.rawValue]),as:UTF8.self)
    }
    func enqueueMemberAdministration(_ intent:MemberAdministrationIntent,activationID:UUID,now:Date=Date(),limits:OperationWorkLimits = .init()) throws -> UUID {
        let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        let bytes=try encoder.encode(intent),identity=try intent.identity,key=try Self.memberAdministrationOrderingKey(intent),time=try Self.commandRetryTimestamp(now)
        guard bytes.count<=4_096,Double(intent.confirmedUntilMilliseconds)/1_000>time,
            Double(intent.confirmedUntilMilliseconds)/1_000-time<=120.001 else { throw MemberAdministrationValidationError.invalidIntent }
        return try databasePool.write { db in
            guard try String.fetchOne(db,sql:"SELECT user_id FROM local_installation WHERE singleton=1")==intent.actorUserID.rawValue else { throw OperationWorkError.accountMismatch }
            if let row=try Row.fetchOne(db,sql:"SELECT * FROM member_administration_intents WHERE identity_key=?",arguments:[identity.storageKey]) {
                let existing=try Self.decodeMemberAdministration(row,db:db)
                guard existing.intent==intent else { throw OperationWorkError.identityConflict };return existing.id
            }
            guard try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM member_administration_intents i LEFT JOIN operation_work w USING(work_id) WHERE i.ordering_key=? AND i.preparation_state<>'cancelled' AND (i.work_id IS NULL OR w.scheduling_state<>'finished'))",arguments:[key])==false else { throw MemberAdministrationAdmissionError.confirmationRequired }
            try Self.requireOperationCapacity(adding:Self.memberAdministrationReservation,limits:limits,db:db)
            let id=UUID()
            try db.execute(sql:"INSERT INTO member_administration_intents(intent_id,identity_key,account_id,room_id,target_user_id,ordering_key,intent,payload_bytes,confirmation_activation_id,preparation_state,preparation_next_at) VALUES(?,?,?,?,?,?,?,?,?,'ready',?)",arguments:[id.uuidString,identity.storageKey,intent.actorUserID.rawValue,intent.roomID.rawValue,intent.targetUserID.rawValue,key,bytes,Self.memberAdministrationReservation,activationID.uuidString,time])
            return id
        }
    }
    static func decodeMemberAdministration(_ row:Row,db:Database) throws -> MemberAdministrationPending {
        guard let id=UUID(uuidString:row["intent_id"]),let activation=UUID(uuidString:row["confirmation_activation_id"]),
            let state=MemberAdministrationPreparationState(rawValue:row["preparation_state"]) else { throw OperationWorkError.invalidRecord }
        let intent=try JSONDecoder().decode(MemberAdministrationIntent.self,from:row["intent"])
        guard try intent.identity.storageKey==row["identity_key"] as String,intent.actorUserID.rawValue==row["account_id"] as String,
            intent.roomID.rawValue==row["room_id"] as String,intent.targetUserID.rawValue==row["target_user_id"] as String,
            try memberAdministrationOrderingKey(intent)==row["ordering_key"] as String else { throw OperationWorkError.identityConflict }
        let command=try (row["command"] as Data?).map { try JSONDecoder().decode(MemberAdministrationCommand.self,from:$0) }
        let work=try (row["work_id"] as String?).map { value -> OperationWork in
            guard let id=UUID(uuidString:value) else { throw OperationWorkError.invalidRecord };return try requireOperationWork(id,db:db)
        }
        if let command,let work { guard command.intent==intent,try command.identity==work.identity,try command.fingerprint==work.fingerprint else { throw OperationWorkError.identityConflict } }
        let attempts:Int=row["preparation_attempts"]
        guard (0...5).contains(attempts),(command != nil)==(work != nil),(work != nil)==(state == .frozen) else { throw OperationWorkError.invalidRecord }
        return .init(id:id,intent:intent,command:command,work:work,preparationState:state,preparationAttempts:attempts,nextPreparationAt:Date(timeIntervalSince1970:row["preparation_next_at"]),confirmationActivationID:activation,preparationCode:row["last_preparation_code"])
    }
    func memberAdministrationPending(id:UUID) throws -> MemberAdministrationPending {
        try databasePool.read { db in guard let row=try Row.fetchOne(db,sql:"SELECT * FROM member_administration_intents WHERE intent_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord };return try Self.decodeMemberAdministration(row,db:db) }
    }
    func beginMemberAdministrationPreparation(now:Date=Date()) throws -> MemberAdministrationPending? {
        try beginRoomDraftPreparation(in: .memberAdministration, now: now, decode: Self.decodeMemberAdministration) { $0.intent.confirmedUntilMilliseconds }
    }
    func freezeMemberAdministration(id:UUID,admission:MemberAdministrationAdmission,now:Date=Date(),limits:OperationWorkLimits = .init()) throws -> UUID? {
        try databasePool.write { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT * FROM member_administration_intents WHERE intent_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let pending=try Self.decodeMemberAdministration(row,db:db)
            guard pending.preparationState == .ready,pending.work==nil else { return nil }
            let command=try MemberAdministrationCommand(intent:pending.intent,admission:admission),encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
            let bytes=try encoder.encode(command)
            guard bytes.count<=4_096 else { throw OperationWorkError.invalidRecord }
            let workID=UUID()
            _ = try Self.insertOperationWork(.init(id:workID,intentID:id,identity:command.identity,fingerprint:command.fingerprint,orderingKey:row["ordering_key"],payloadBytes:Self.memberAdministrationReservation,admissionDeadline:Date(timeIntervalSince1970:Double(admission.expiresAtMilliseconds)/1_000)),now:now,limits:limits,db:db)
            try db.execute(sql:"UPDATE member_administration_intents SET command=?,work_id=?,preparation_state='frozen' WHERE intent_id=?",arguments:[bytes,workID.uuidString,id.uuidString])
            return workID
        }
    }
    func memberAdministrationCommand(workID:UUID) throws -> MemberAdministrationCommand {
        try databasePool.read { db in guard let row=try Row.fetchOne(db,sql:"SELECT * FROM member_administration_intents WHERE work_id=?",arguments:[workID.uuidString]),let command=try Self.decodeMemberAdministration(row,db:db).command else { throw OperationWorkError.invalidRecord };return command }
    }
    func completeMemberAdministration(_ receipt:MemberAdministrationReceipt,command:MemberAdministrationCommand,now:Date=Date()) throws {
        guard receipt.validates(command:command) else { throw MemberAdministrationValidationError.invalidReceipt }
        let state:OperationExecutionState
        switch receipt.outcome { case .applied,.alreadySatisfied:state = .committed;case .closed:state = .closed;case .rejected(.membershipChanged):state = .conflicted;case .rejected:state = .rejected }
        try completeOperationWork(.init(identity:receipt.identity,fingerprint:receipt.fingerprint,state:state,receipt:receipt),now:now)
    }
    func replaceMemberAdministrationDraft(id:UUID,intent:MemberAdministrationIntent,activationID:UUID,now:Date) throws -> UUID {
        let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        let bytes=try encoder.encode(intent),identity=try intent.identity,key=try Self.memberAdministrationOrderingKey(intent),time=try Self.commandRetryTimestamp(now)
        guard bytes.count<=4096,Double(intent.confirmedUntilMilliseconds)/1000>time,Double(intent.confirmedUntilMilliseconds)/1000-time<=120.001 else { throw MemberAdministrationValidationError.invalidIntent }
        return try databasePool.write { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT * FROM member_administration_intents WHERE intent_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let previous=try Self.decodeMemberAdministration(row,db:db)
            guard previous.work==nil,previous.preparationState == .paused,previous.intent.actorUserID==intent.actorUserID,previous.intent.targetUserID==intent.targetUserID,previous.intent.roomID==intent.roomID,previous.intent.action==intent.action else { throw OperationWorkError.invalidTransition }
            try Self.requireOperationCapacity(adding:Self.memberAdministrationReservation,excludingIntent:id,limits:.init(),db:db)
            let replacement=UUID()
            try db.execute(sql:"UPDATE member_administration_intents SET preparation_state='cancelled' WHERE intent_id=?",arguments:[id.uuidString])
            try db.execute(sql:"INSERT INTO member_administration_intents(intent_id,identity_key,account_id,room_id,target_user_id,ordering_key,intent,payload_bytes,confirmation_activation_id,preparation_state,preparation_next_at) VALUES(?,?,?,?,?,?,?,?,?,'ready',?)",arguments:[replacement.uuidString,identity.storageKey,intent.actorUserID.rawValue,intent.roomID.rawValue,intent.targetUserID.rawValue,key,bytes,Self.memberAdministrationReservation,activationID.uuidString,max(previous.nextPreparationAt.timeIntervalSince1970,time)])
            return replacement
        }
    }
    func discardMemberAdministrationDraft(id:UUID,accountID:UserID) throws {
        try databasePool.write { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT * FROM member_administration_intents WHERE intent_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let pending=try Self.decodeMemberAdministration(row,db:db)
            guard pending.intent.actorUserID==accountID,pending.work==nil else { throw OperationWorkError.invalidTransition }
            try db.execute(sql:"UPDATE member_administration_intents SET preparation_state='cancelled' WHERE intent_id=?",arguments:[id.uuidString])
        }
    }
}

extension GRDBLocalSyncStore {
    public nonisolated func memberAdministrationUpdates(roomID:RoomID) -> AsyncThrowingStream<[MemberAdministrationPending],any Error> {
        return databasePool.values { db in
            try Row.fetchAll(db,sql:"SELECT i.* FROM member_administration_intents i LEFT JOIN operation_work w USING(work_id) WHERE i.room_id=? AND i.preparation_state<>'cancelled' ORDER BY CASE WHEN w.scheduling_state='finished' THEN 1 ELSE 0 END,i.local_sequence DESC LIMIT 2200",arguments:[roomID.rawValue]).map { try Self.decodeMemberAdministration($0,db:db) }
        }
    }
}
