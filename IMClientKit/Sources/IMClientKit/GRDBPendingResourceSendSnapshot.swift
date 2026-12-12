import Foundation
import GRDB
import IMCore

public struct PreparingResourceSendPresentation: Sendable {
    public let id: UUID
    public let createdAt: Date
    public let text: String
    public let completed: Int
    public let total: Int
    public let isPaused: Bool
    public let isUserPaused: Bool
    public let isExpired: Bool
    public let isRejected: Bool
    public let isProcessing: Bool
    public let uploads: [Upload]

    public struct Upload: Hashable, Sendable {
        public let jobID: UUID
        public let totalBytes: Int64
        public let confirmedBytes: Int64
        public let acceptsProgress: Bool
        let confirmedParts: Set<Int>

        /// A status query is crash recovery metadata, not a receipt. A late
        /// sample for a part already in the journal must not count twice.
        public func transferredBytes(attempt: ResourceTransferAttemptProgress?) -> Int64 {
            guard acceptsProgress, let attempt, attempt.transferredBytes > 0,
                  attempt.transferredBytes <= attempt.expectedBytes else { return confirmedBytes }
            if let number = attempt.partNumber {
                guard !confirmedParts.contains(number), attempt.expectedBytes <= totalBytes - confirmedBytes else { return confirmedBytes }
                return confirmedBytes + attempt.transferredBytes
            }
            guard attempt.expectedBytes == totalBytes else { return confirmedBytes }
            return max(confirmedBytes, attempt.transferredBytes)
        }
    }

    public init(
        id: UUID,
        createdAt: Date,
        text: String,
        completed: Int,
        total: Int,
        isPaused: Bool,
        isUserPaused: Bool,
        isExpired: Bool,
        isRejected: Bool,
        isProcessing: Bool,
        uploads: [Upload] = []
    ) {
        self.id = id
        self.createdAt = createdAt
        self.text = text
        self.completed = completed
        self.total = total
        self.isPaused = isPaused
        self.isUserPaused = isUserPaused
        self.isExpired = isExpired
        self.isRejected = isRejected
        self.isProcessing = isProcessing
        self.uploads = uploads
    }
}

public struct PendingResourceSendSnapshot: Sendable {
    public struct LocalImage: Hashable, Sendable {
        public let jobID: UUID
        public let mediaID: MediaID
        public let dimensions: LocalResourceImageDimensions
        public let contentType: String
        public let durationMilliseconds: Int64?
        public let posterJPEG: Data?

        public var isVideo: Bool { contentType.hasPrefix("video/") }

        public init(
            jobID: UUID,
            mediaID: MediaID,
            dimensions: LocalResourceImageDimensions,
            contentType: String = "image/jpeg",
            durationMilliseconds: Int64? = nil,
            posterJPEG: Data? = nil
        ) {
            self.jobID = jobID
            self.mediaID = mediaID
            self.dimensions = dimensions
            self.contentType = contentType
            self.durationMilliseconds = durationMilliseconds
            self.posterJPEG = posterJPEG
        }
    }
    public let preparing: [PreparingResourceSendPresentation]
    public let submitted: [SubmittedSendIntent]
    public let hasNext: Bool
    public let localImages: [UUID: [LocalImage]]
}

extension GRDBLocalSyncStore {
    /// Preparation and submission share one snapshot, so handoff cannot duplicate
    /// or remove a row between dependency lookups. Payload blobs stay in the journal.
    public func pendingResourceSendSnapshot(in roomID: RoomID, page: Int, now: Date = Date()) throws -> PendingResourceSendSnapshot {
        guard page >= 0, page <= Int.max / 200 - 1 else { throw ResourceJournalError.invalidRecord }
        return try databasePool.read { db in
            try Self.readPendingResourceSends(in: roomID, page: page, now: now, db: db)
        }
    }

    static func readPendingResourceSends(in roomID: RoomID, page: Int, now: Date, db: Database) throws -> PendingResourceSendSnapshot {
        let preparing: [PreparingResourceSendPresentation]
        if page == 0 {
            let preparingRows = try Row.fetchAll(db, sql: """
                WITH visible AS (
                    SELECT intent_id, text, attempts, created_at, admission_deadline FROM send_intents
                    WHERE room_id = ? AND stage = 'preparing'
                    ORDER BY created_at, intent_id LIMIT 200
                ), dependencies AS (
                    SELECT d.intent_id, d.job_id, 'upload' AS kind
                    FROM visible v JOIN send_intent_dependencies d USING(intent_id)
                    UNION ALL
                    SELECT d.intent_id, d.job_id, 'import' AS kind
                    FROM visible v JOIN send_intent_import_dependencies d USING(intent_id)
                )
                SELECT v.intent_id, v.created_at, v.text, COUNT(d.job_id) AS total,
                    SUM(CASE WHEN j.stage = 'ready' OR r.stage = 'ready' THEN 1 ELSE 0 END) AS completed,
                    MAX(v.attempts >= 5 OR COALESCE(j.stage = 'paused', 0) OR COALESCE(r.attempts >= 5, 0)) AS paused,
                    MAX(COALESCE(j.user_control='pause' AND j.stage NOT IN ('ready','cancelled','rejected','expired'),0) OR COALESCE(r.user_control='pause' AND r.stage NOT IN ('ready','cancelled','failed'),0)) AS user_paused,
                    MAX(COALESCE(j.stage = 'expired', 0) OR COALESCE(j.bindable_until <= ?, 0)
                        OR COALESCE(r.stage = 'ready' AND json_extract(CAST(r.status AS TEXT), '$.bindableUntilUnixMilliseconds') / 1000.0 <= ?, 0)
                        OR v.admission_deadline / 1000.0 <= ?) AS expired,
                    MAX(COALESCE(j.stage = 'rejected', 0) OR COALESCE(r.stage = 'failed', 0)) AS rejected,
                    MIN(COALESCE(j.stage, r.stage, '') IN ('ready','processing'))
                        AND MAX(COALESCE(j.stage, r.stage, '') = 'processing') AS processing
                FROM visible v LEFT JOIN dependencies d USING(intent_id)
                LEFT JOIN resource_transfer_jobs j ON j.job_id = d.job_id AND d.kind = 'upload'
                LEFT JOIN resource_import_jobs r ON r.job_id = d.job_id AND d.kind = 'import'
                GROUP BY v.intent_id ORDER BY v.created_at, v.intent_id
                """, arguments: [roomID.rawValue, now.timeIntervalSince1970, now.timeIntervalSince1970, now.timeIntervalSince1970])
            let preparingIDs = try preparingRows.map { row -> UUID in
                guard let id = UUID(uuidString: row["intent_id"]) else { throw ResourceJournalError.invalidRecord }
                return id
            }
            var uploadJobsByIntent: [UUID: [PreparingResourceSendPresentation.Upload]] = [:]
            if !preparingIDs.isEmpty {
                let placeholders = Array(repeating: "?", count: preparingIDs.count).joined(separator: ",")
                let depRows = try Row.fetchAll(db, sql: """
                    SELECT d.intent_id, j.job_id, a.byte_count, j.stage,
                           j.stage='transferring' AND j.user_control='run' AND NOT j.cancellation_requested AS accepts_progress,
                           j.session
                    FROM send_intent_dependencies d
                    JOIN resource_transfer_jobs j USING(job_id)
                    JOIN resource_local_assets a ON a.asset_id=j.local_asset_id
                    WHERE d.intent_id IN (\(placeholders))
                    ORDER BY d.intent_id, d.ordinal
                    """, arguments: StatementArguments(preparingIDs.map(\.uuidString)))
                for dep in depRows {
                    guard let intentID = UUID(uuidString: dep["intent_id"]),
                          let jobID = UUID(uuidString: dep["job_id"]) else { throw ResourceJournalError.invalidRecord }
                    let total: Int64 = dep["byte_count"]
                    let stage: String = dep["stage"]
                    let complete = stage == "ready" || stage == "processing"
                    var confirmed: Int64 = complete ? total : 0
                    var numbers = Set<Int>()
                    if !complete, let data: Data = dep["session"] {
                        let session = try JSONDecoder().decode(ResourceUploadSession.self, from: data)
                        for part in session.confirmedParts {
                            guard part.byteCount <= total - confirmed else { throw ResourceJournalError.invalidRecord }
                            confirmed += part.byteCount
                            numbers.insert(part.number)
                        }
                    }
                    uploadJobsByIntent[intentID, default: []].append(.init(jobID: jobID, totalBytes: total,
                        confirmedBytes: confirmed, acceptsProgress: dep["accepts_progress"], confirmedParts: numbers))
                }
            }
            preparing = zip(preparingRows, preparingIDs).map { row, id in
                .init(id: id, createdAt: Date(timeIntervalSince1970: row["created_at"]), text: row["text"], completed: row["completed"], total: row["total"],
                      isPaused: row["paused"], isUserPaused: row["user_paused"], isExpired: row["expired"],
                      isRejected: row["rejected"], isProcessing: row["processing"],
                      uploads: uploadJobsByIntent[id] ?? [])
            }
        } else { preparing = [] }
        let submitted = try Self.readSubmittedSendIntents(in: roomID, limit: 201, offset: page * 200, db: db)
        let ids = preparing.map(\.id) + submitted.prefix(200).map(\.id)
        var images: [UUID: [PendingResourceSendSnapshot.LocalImage]] = [:]
        if !ids.isEmpty {
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let rows = try Row.fetchAll(db, sql: """
                SELECT d.intent_id,j.job_id,j.media_id,a.pixel_width,a.pixel_height,a.content_type,a.duration_ms,a.poster_jpeg
                FROM send_intent_dependencies d
                JOIN resource_transfer_jobs j USING(job_id)
                JOIN resource_local_assets a ON a.asset_id=j.local_asset_id
                WHERE d.intent_id IN (\(placeholders)) AND a.pixel_width IS NOT NULL
                ORDER BY d.intent_id,d.ordinal
                """, arguments: StatementArguments(ids.map(\.uuidString)))
            for row in rows {
                guard let intent = UUID(uuidString: row["intent_id"]), let job = UUID(uuidString: row["job_id"]) else { throw ResourceJournalError.invalidRecord }
                images[intent, default: []].append(.init(
                    jobID: job,
                    mediaID: try .init(row["media_id"]),
                    dimensions: try .init(width: row["pixel_width"], height: row["pixel_height"]),
                    contentType: row["content_type"],
                    durationMilliseconds: row["duration_ms"],
                    posterJPEG: row["poster_jpeg"]
                ))
            }
        }
        return .init(preparing: preparing, submitted: Array(submitted.prefix(200)), hasNext: submitted.count > 200, localImages: images)
    }
}
