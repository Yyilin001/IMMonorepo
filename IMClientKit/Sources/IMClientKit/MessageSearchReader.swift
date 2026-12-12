import Dispatch
import Foundation
import GRDB
import IMCore
import MessageSubstringSearch

struct DamagedSearchIndex: Error {
    let generation: Int64
}

actor MessageSearchReader {
    private let queue = SerialQueue(label: "IM.messageSearch.reader", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let primaryStatePool: DatabasePool
    private let searchPool: DatabasePool?
    private let lifetime: SearchLifetime
    private let storageIncarnation: UUID?
    private let instance = UUID()

    init(primary: DatabasePool, search: DatabasePool?, lifetime: SearchLifetime, storageIncarnation: UUID?) {
        self.storageIncarnation = storageIncarnation
        primaryStatePool = primary
        searchPool = search
        self.lifetime = lifetime
    }

    /// 执行一次消息搜索。
    ///
    /// 全文索引只给出候选；每个候选在成为命中之前都会与权威数据库的当前修订比对，
    /// 因此滞后或崩溃过的索引最多漏掉近期文本，绝不会暴露已被编辑、撤回或重置的消息。
    ///
    /// - Parameter request: 搜索请求。
    /// - Returns: 搜索结果分页。
    /// - Throws: 文本与筛选条件均为空、条数越界、索引不可用或游标与范围不匹配时抛出
    ///   ``MessageSearchError``；其余失败来自存储。
    func searchMessages(_ request: MessageSearchRequest) async throws -> MessageSearchPage {
        try lifetime.check()
        guard searchPool != nil else { throw MessageSearchError.indexUnavailable(.building) }
        guard (1 ... 100).contains(request.limit) else { throw MessageSearchError.invalidPageSize }
        let query = try SubstringSearchText(request.query)
        let hasSenderFilter: Bool
        switch request.scope {
        case .sender: hasSenderFilter = true
        case .allMessages, .room: hasSenderFilter = request.senderUserID != nil
        }
        guard !query.isEmpty || request.contentFilter != .all || hasSenderFilter else {
            throw MessageSearchError.emptyQuery
        }
        let primaryState = try await primaryStatePool.read { db in
            (try GRDBLocalSyncStore.readMessageSearchIndexState(db: db), try GRDBLocalSyncStore.messageSearchIndexGeneration(db: db))
        }
        guard primaryState.0 == .ready else { throw MessageSearchError.indexUnavailable(primaryState.0) }
        return try await page(request, query: query, generation: primaryState.1)
    }

    private struct IndexedCandidate {
        let messageID: MessageID
        let roomID: RoomID
        let roomSequence: UInt64
        let createdAt: Date
        let revision: Int64
    }

    private func page(_ request: MessageSearchRequest, query: SubstringSearchText, generation: Int64) async throws -> MessageSearchPage {
        guard let searchPool else { throw MessageSearchError.indexUnavailable(.building) }
        let match = Self.messageSearchMatch(scope: request.scope, query: query)
        let context = MessageSearchCursor.Context(storageIncarnation: storageIncarnation, instance: instance, generation: generation, scope: request.scope,
                                                   content: request.contentFilter, sender: request.senderUserID, tokens: query.encodedPhrase)
        var cursor = request.cursor
        if let cursor, cursor.context != context { throw MessageSearchError.cursorDoesNotMatchScope }
        if request.contentFilter == .link && query.isEmpty {
            return try await linkPage(request, generation: generation, context: context, initialCursor: cursor)
        }
        var watermark = cursor?.watermark
        var hits: [MessageSearchHit] = []
        let batchSize = max(128, request.limit * 2)
        let budget = max(512, min(2000, request.limit * 20))
        var scanned = 0
        while scanned < budget {
            try lifetime.check()
            let limit = min(batchSize, budget - scanned)
            let previous = cursor, firstWatermark = watermark
            let batch: (Int64, [IndexedCandidate])
            do {
                batch = try await searchPool.read { db in
                    guard let state = try Row.fetchOne(db, sql: "SELECT generation, commit_sequence FROM search_publication WHERE singleton = 1"),
                          try GRDBLocalSyncStore.searchInteger(state, "generation") == generation else {
                        throw DamagedSearchIndex(generation: generation)
                    }
                    let raw: DatabaseValue = state["commit_sequence"]
                    guard case .int64(let sequence) = raw.storage, sequence >= 0 else { throw ClientProjectionError.invalidMessagePayload }
                    let bound = firstWatermark ?? sequence
                    guard bound >= 0, bound <= sequence else { throw MessageSearchError.cursorDoesNotMatchScope }
                    let rows = try Self.searchCandidateRows(match: match, request: request, generation: generation,
                        cursor: previous, watermark: bound, limit: limit, db: db)
                    return (bound, try rows.map(Self.searchCandidate))
                }
            } catch let error as DatabaseError {
                if error.resultCode == .SQLITE_ERROR,
                   (try? await searchPool.read { try GRDBLocalSyncStore.isCurrentSearchSchema($0) }) == false {
                    throw DamagedSearchIndex(generation: generation)
                }
                if error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB {
                    throw DamagedSearchIndex(generation: generation)
                }
                throw error
            }
            watermark = batch.0
            let candidates = batch.1
            let messages = try await Self.currentMessages(
                candidates,
                generation: generation,
                requireLink: request.contentFilter == .link,
                primary: primaryStatePool
            )
            scanned += candidates.count
            for (i, candidate) in candidates.enumerated() {
                try lifetime.check()
                cursor = Self.searchCursor(for: candidate, watermark: batch.0, context: context)
                guard var hit = messages[candidate.messageID.rawValue] else { continue }
                if !query.isEmpty {
                    hit.matchRanges = try request.previewHighlights
                        ? query.previewRanges(in: hit.text, characterCount: MessageSearchRequest.previewCharacterCount)
                        : query.matchingRanges(in: hit.text)
                    if hit.matchRanges.isEmpty {
                        // Recheck the current visible revision. A stale index
                        // entry cannot reveal a deleted or renamed attachment.
                        for media in hit.mediaPresentations {
                            guard let name = media.resourceDescriptor?.displayName.value,
                                  Self.includes(media.kind, filter: request.contentFilter),
                                  try !query.matchingRanges(in: name).isEmpty else { continue }
                            hit.matchedAttachmentIDs.insert(media.mediaID)
                        }
                        guard !hit.matchedAttachmentIDs.isEmpty else { continue }
                    }
                }
                hits.append(hit)
                if hits.count == request.limit {
                    try lifetime.check()
                    return .init(hits: hits, nextCursor: i + 1 < candidates.count || candidates.count == limit ? cursor : nil)
                }
            }
            if candidates.count < limit { break }
        }
        try lifetime.check()
        return .init(hits: hits, nextCursor: scanned == budget ? cursor : nil)
    }

    private func linkPage(
        _ request: MessageSearchRequest,
        generation: Int64,
        context: MessageSearchCursor.Context,
        initialCursor: MessageSearchCursor?
    ) async throws -> MessageSearchPage {
        guard let searchPool else { throw MessageSearchError.indexUnavailable(.building) }
        let firstWatermark = initialCursor?.watermark
        let bound: Int64
        do {
            bound = try await searchPool.read { db in
                guard let state = try Row.fetchOne(db, sql: "SELECT generation, commit_sequence FROM search_publication WHERE singleton = 1"),
                      try GRDBLocalSyncStore.searchInteger(state, "generation") == generation else {
                    throw DamagedSearchIndex(generation: generation)
                }
                let raw: DatabaseValue = state["commit_sequence"]
                guard case .int64(let sequence) = raw.storage, sequence >= 0 else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                let resolved = firstWatermark ?? sequence
                guard resolved >= 0, resolved <= sequence else {
                    throw MessageSearchError.cursorDoesNotMatchScope
                }
                return resolved
            }
        } catch let error as DatabaseError {
            if error.resultCode == .SQLITE_ERROR,
               (try? await searchPool.read { try GRDBLocalSyncStore.isCurrentSearchSchema($0) }) == false {
                throw DamagedSearchIndex(generation: generation)
            }
            if error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB {
                throw DamagedSearchIndex(generation: generation)
            }
            throw error
        }

        struct DecodedLinkRow: Sendable {
            let candidate: IndexedCandidate
            let hit: MessageSearchHit?
        }

        var cursor = initialCursor
        var hits: [MessageSearchHit] = []
        let batchSize = max(64, request.limit * 2)
        let budget = max(512, min(2000, request.limit * 20))
        var scanned = 0
        while scanned < budget {
            try lifetime.check()
            let limit = min(batchSize, budget - scanned)
            let previous = cursor
            let decodedRows = try await primaryStatePool.read { db -> [DecodedLinkRow] in
                guard try GRDBLocalSyncStore.readMessageSearchIndexState(db: db) == .ready,
                      try GRDBLocalSyncStore.messageSearchIndexGeneration(db: db) == generation else {
                    throw MessageSearchError.indexUnavailable(.building)
                }
                var clauses = [
                    "is_withdrawn = 0",
                    "(entities LIKE '%\"link\"%' OR lower(text_body) LIKE '%http://%' OR lower(text_body) LIKE '%https://%')"
                ]
                var arguments: [DatabaseValueConvertible] = []
                switch request.scope {
                case .room(let roomID):
                    clauses.append("room_id = ?")
                    arguments.append(roomID.rawValue)
                case .allMessages:
                    break
                case .sender(let userID):
                    clauses.append("sender_user_id = ?")
                    arguments.append(userID.rawValue)
                }
                if let senderUserID = request.senderUserID {
                    clauses.append("sender_user_id = ?")
                    arguments.append(senderUserID.rawValue)
                }
                let base = """
                    SELECT message_id, message_revision, room_id, room_sequence, sender_user_id, server_created_at, text_body, media_presentations, entities
                    FROM message_projections
                    WHERE \(clauses.joined(separator: " AND "))
                    """
                let rows: [Row]
                switch (request.scope, previous?.storage) {
                case (.room, nil):
                    arguments.append(limit)
                    rows = try Row.fetchAll(db, sql: base + " ORDER BY room_sequence DESC, message_id DESC LIMIT ?", arguments: StatementArguments(arguments))
                case (.room, .room(_, let sequence, let messageID)):
                    arguments += [try GRDBLocalSyncStore.storageInteger(sequence), try GRDBLocalSyncStore.storageInteger(sequence), messageID.rawValue, limit]
                    rows = try Row.fetchAll(db, sql: base + " AND (room_sequence < ? OR (room_sequence = ? AND message_id < ?)) ORDER BY room_sequence DESC, message_id DESC LIMIT ?", arguments: StatementArguments(arguments))
                case (.allMessages, nil), (.sender, nil):
                    arguments.append(limit)
                    rows = try Row.fetchAll(db, sql: base + " ORDER BY server_created_at DESC, message_id DESC LIMIT ?", arguments: StatementArguments(arguments))
                case (.allMessages, .global(let createdAt, let messageID)), (.sender, .global(let createdAt, let messageID)):
                    arguments += [createdAt.timeIntervalSince1970, createdAt.timeIntervalSince1970, messageID.rawValue, limit]
                    rows = try Row.fetchAll(db, sql: base + " AND (server_created_at < ? OR (server_created_at = ? AND message_id < ?)) ORDER BY server_created_at DESC, message_id DESC LIMIT ?", arguments: StatementArguments(arguments))
                default:
                    throw MessageSearchError.cursorDoesNotMatchScope
                }
                return try rows.map { row in
                    let candidate = try Self.searchCandidate(row)
                    let text = row["text_body"] as String? ?? ""
                    let mediaPresentations = try GRDBLocalSyncStore.decodeMediaPresentations(row["media_presentations"] as String? ?? "[]")
                    let entities = try GRDBLocalSyncStore.decodeEntities(row["entities"] as String? ?? "[]", text: text)
                    let hit: MessageSearchHit? = Self.containsLink(text: text, entities: entities)
                        ? try MessageSearchHit(
                            messageID: candidate.messageID,
                            roomID: candidate.roomID,
                            roomSequence: candidate.roomSequence,
                            senderUserID: .init(row["sender_user_id"] as String),
                            text: text,
                            createdAt: candidate.createdAt,
                            mediaPresentations: mediaPresentations,
                            entities: entities
                        )
                        : nil
                    return DecodedLinkRow(candidate: candidate, hit: hit)
                }
            }
            scanned += decodedRows.count
            for (index, item) in decodedRows.enumerated() {
                try lifetime.check()
                cursor = Self.searchCursor(for: item.candidate, watermark: bound, context: context)
                guard let hit = item.hit else { continue }
                hits.append(hit)
                if hits.count == request.limit {
                    try lifetime.check()
                    return .init(hits: hits, nextCursor: index + 1 < decodedRows.count || decodedRows.count == limit ? cursor : nil)
                }
            }
            if decodedRows.count < limit { break }
        }
        try lifetime.check()
        return .init(hits: hits, nextCursor: scanned == budget ? cursor : nil)
    }

    private static func currentMessages(
        _ candidates: [IndexedCandidate],
        generation: Int64,
        requireLink: Bool,
        primary: DatabasePool
    ) async throws -> [String: MessageSearchHit] {
        try await primary.read { db in
            guard try GRDBLocalSyncStore.readMessageSearchIndexState(db: db) == .ready,
                  try GRDBLocalSyncStore.messageSearchIndexGeneration(db: db) == generation else {
                throw MessageSearchError.indexUnavailable(.building)
            }
            guard !candidates.isEmpty else { return [:] }
            let expected = Dictionary(uniqueKeysWithValues: candidates.map { ($0.messageID.rawValue, $0) })
            let ids = Array(expected.keys)
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let rows = try Row.fetchAll(db, sql: "SELECT message_id,message_revision,room_id,room_sequence,sender_user_id,server_created_at,text_body,media_presentations,entities FROM message_projections WHERE is_withdrawn=0 AND message_id IN (\(placeholders))", arguments: StatementArguments(ids))
            var result: [String: MessageSearchHit] = [:]
            for row in rows {
                let id: String = row["message_id"]
                guard let item = expected[id], try GRDBLocalSyncStore.searchInteger(row, "message_revision") == item.revision,
                      row["room_id"] as String == item.roomID.rawValue,
                      UInt64(try GRDBLocalSyncStore.searchInteger(row, "room_sequence")) == item.roomSequence,
                      Date(timeIntervalSince1970: row["server_created_at"]) == item.createdAt else { continue }
                let text = row["text_body"] as String? ?? ""
                let mediaPresentations = try GRDBLocalSyncStore.decodeMediaPresentations(row["media_presentations"] as String? ?? "[]")
                let entities = try GRDBLocalSyncStore.decodeEntities(row["entities"] as String? ?? "[]", text: text)
                if requireLink && !containsLink(text: text, entities: entities) { continue }
                result[id] = try MessageSearchHit(
                    messageID: item.messageID,
                    roomID: item.roomID,
                    roomSequence: item.roomSequence,
                    senderUserID: .init(row["sender_user_id"] as String),
                    text: text,
                    createdAt: item.createdAt,
                    mediaPresentations: mediaPresentations,
                    entities: entities
                )
            }
            return result
        }
    }

    private static func includes(_ kind: MediaPresentation.Kind, filter: MessageSearchContentFilter) -> Bool {
        switch filter {
        case .all, .media: true
        case .visualMedia: kind == .image || kind == .animatedImage || kind == .video
        case .image: kind == .image || kind == .animatedImage
        case .audio: kind == .audio
        case .video: kind == .video
        case .file: kind == .file
        case .link: false
        }
    }

    private static func containsLink(text: String, entities: [MessageEntity]) -> Bool {
        if entities.contains(where: { $0.kind == .link && $0.linkURL != nil }) {
            return true
        }
        let lowered = text.lowercased()
        guard lowered.contains("http://") || lowered.contains("https://") else { return false }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return false
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return detector.matches(in: text, options: [], range: range).contains { match in
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = url.host, !host.isEmpty else { return false }
            return true
        }
    }

    private static func messageSearchMatch(scope: MessageSearchScope, query: SubstringSearchText) -> String? {
        var clauses: [String] = []
        switch scope {
        case .room(let roomID): clauses.append("room_scope : " + searchToken(prefix: "r", text: roomID.rawValue))
        case .allMessages: break
        case .sender(let userID): clauses.append("sender_scope : " + searchToken(prefix: "s", text: userID.rawValue))
        }
        if query.isEmpty { return nil }
        clauses.append("tokens : \"\(query.encodedPhrase)\"")
        return clauses.joined(separator: " AND ")
    }

    private static func searchCandidateRows(match: String?, request: MessageSearchRequest, generation: Int64, cursor: MessageSearchCursor?, watermark: Int64, limit: Int, db: Database) throws -> [Row] {
        var clauses = ["d.generation = ?", "d.indexed_commit <= ?"]
        var arguments: [DatabaseValueConvertible] = [generation, watermark]
        let from: String
        if let match {
            from = "message_char_fts JOIN search_documents d ON d.rowid = message_char_fts.rowid"
            clauses.append("message_char_fts MATCH ?")
            arguments.append(match)
        } else { from = "search_documents d" }
        switch request.scope {
        case .room(let roomID): clauses.append("d.room_id = ?"); arguments.append(roomID.rawValue)
        case .allMessages: break
        case .sender(let userID): clauses.append("d.sender_user_id = ?"); arguments.append(userID.rawValue)
        }
        if let senderUserID = request.senderUserID { clauses.append("d.sender_user_id = ?"); arguments.append(senderUserID.rawValue) }
        switch request.contentFilter {
        case .all, .link: break
        case .media: clauses.append("json_array_length(d.media_presentations) > 0")
        case .visualMedia:
            clauses.append("EXISTS (SELECT 1 FROM json_each(d.media_presentations) WHERE json_extract(json_each.value, '$.kind') IN ('image', 'animated_image', 'video'))")
        case .image:
            clauses.append("EXISTS (SELECT 1 FROM json_each(d.media_presentations) WHERE json_extract(json_each.value, '$.kind') IN ('image', 'animated_image'))")
        case .video, .file, .audio:
            clauses.append("EXISTS (SELECT 1 FROM json_each(d.media_presentations) WHERE json_extract(json_each.value, '$.kind') = ?)")
            arguments.append(request.contentFilter.rawValue)
        }
        let base = "SELECT d.message_id, d.room_id, d.room_sequence, d.message_revision, d.server_created_at FROM \(from) WHERE \(clauses.joined(separator: " AND "))"
        switch (request.scope, cursor?.storage) {
        case (.room, nil):
            arguments.append(limit)
            return try Row.fetchAll(db, sql: base + " ORDER BY d.room_sequence DESC, d.message_id DESC LIMIT ?", arguments: StatementArguments(arguments))
        case (.room, .room(_, let sequence, let messageID)):
            arguments += [try GRDBLocalSyncStore.storageInteger(sequence), try GRDBLocalSyncStore.storageInteger(sequence), messageID.rawValue, limit]
            return try Row.fetchAll(db, sql: base + " AND (d.room_sequence < ? OR (d.room_sequence = ? AND d.message_id < ?)) ORDER BY d.room_sequence DESC, d.message_id DESC LIMIT ?", arguments: StatementArguments(arguments))
        case (.allMessages, nil), (.sender, nil):
            arguments.append(limit)
            return try Row.fetchAll(db, sql: base + " ORDER BY d.server_created_at DESC, d.message_id DESC LIMIT ?", arguments: StatementArguments(arguments))
        case (.allMessages, .global(let createdAt, let messageID)), (.sender, .global(let createdAt, let messageID)):
            arguments += [createdAt.timeIntervalSince1970, createdAt.timeIntervalSince1970, messageID.rawValue, limit]
            return try Row.fetchAll(db, sql: base + " AND (d.server_created_at < ? OR (d.server_created_at = ? AND d.message_id < ?)) ORDER BY d.server_created_at DESC, d.message_id DESC LIMIT ?", arguments: StatementArguments(arguments))
        default: throw MessageSearchError.cursorDoesNotMatchScope
        }
    }

    private static func searchCandidate(_ row: Row) throws -> IndexedCandidate {
        guard let sequence = UInt64(exactly: try GRDBLocalSyncStore.searchInteger(row, "room_sequence")), sequence > 0 else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return try IndexedCandidate(messageID: .init(row["message_id"] as String), roomID: .init(row["room_id"] as String),
            roomSequence: sequence, createdAt: Date(timeIntervalSince1970: row["server_created_at"]),
            revision: GRDBLocalSyncStore.searchInteger(row, "message_revision"))
    }

    private static func searchCursor(for candidate: IndexedCandidate, watermark: Int64,
                                     context: MessageSearchCursor.Context) -> MessageSearchCursor {
        let storage: MessageSearchCursor.Storage = switch context.scope {
        case .room: .room(roomID: candidate.roomID, roomSequence: candidate.roomSequence, messageID: candidate.messageID)
        case .allMessages, .sender: .global(createdAt: candidate.createdAt, messageID: candidate.messageID)
        }
        return .init(storage: storage, context: context, watermark: watermark)
    }
}
