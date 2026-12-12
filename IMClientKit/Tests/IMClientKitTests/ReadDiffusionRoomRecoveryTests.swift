import Foundation
import GRDB
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Synchronization
import Testing

@Suite("Pure read-diffusion mega-group room recovery", .timeLimit(.minutes(1)))
struct ReadDiffusionRoomRecoveryTests {
    @Test("reconnect refreshes advanced mega-group state, unread snapshot, and conversation preview/sort with zero GroupEventPullBatch pulls")
    func reconnectRefreshesAdvancedReadDiffusionRoomWithoutRoomHead() async throws {
        let f = try await ReadDiffusionFixture.make()
        defer { try? FileManager.default.removeItem(at: f.directory) }

        // Initial seed: largeRoom at head 5 (older timestamp), standardRoom at head 2 (newer timestamp).
        await f.wire.configureRoom(
            f.largeRoom,
            head: 5,
            readThrough: 5,
            events: try Self.makeMessageEvents(
                roomID: f.largeRoom,
                senderID: f.sender,
                sequences: 1...5,
                baseTimestampMs: 1_750_000_001_000,
                prefix: "mega-initial"
            )
        )
        await f.wire.configureRoom(
            f.standardRoom,
            head: 2,
            readThrough: 2,
            events: try Self.makeMessageEvents(
                roomID: f.standardRoom,
                senderID: f.sender,
                sequences: 1...2,
                baseTimestampMs: 1_750_000_005_000,
                prefix: "standard-initial"
            )
        )

        let initialEngine = f.makeEngine()
        _ = try await initialEngine.runBudget(userID: f.user, maximumDirectoryPages: 2, maximumRooms: 10)
        await initialEngine.stop()

        // Confirm baseline state before disconnect: directory_complete == 1, work queue empty,
        // zero account_room_heads, standardRoom caught up content via GroupEventPullBatch,
        // largeRoom only synced state + summary (zero background content download), and standardRoom sorts above largeRoom.
        #expect(try await f.store.databasePool.read {
            try Bool.fetchOne($0, sql: "SELECT directory_complete FROM room_recovery_scan WHERE singleton = 1")
        } == true)
        #expect(try await f.store.databasePool.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM room_recovery_work")
        } == 0)
        #expect(try await f.store.databasePool.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM account_room_heads")
        } == 0)
        #expect(try await f.store.groupEventCursor(roomID: f.standardRoom) == 2)
        #expect(try await f.store.groupEventCursor(roomID: f.largeRoom) == 0)
        #expect(await f.wire.contentPulls == 1)
        #expect(try await f.store.roomUnreadSnapshot(roomIDs: [f.largeRoom])[f.largeRoom]?.displayedUnread == 0)
        let initialList = try await f.store.conversationListPage(isArchived: false)
        #expect(initialList.entries.map(\.roomID) == [f.standardRoom, f.largeRoom])

        // While offline, unopened mega-group advances to head 500 with ZERO 'room_head' records in user_sync_log.
        let latestOfflineEvent = try Self.makeMessageEvents(
            roomID: f.largeRoom,
            senderID: f.sender,
            sequences: 500...500,
            baseTimestampMs: 1_750_000_010_000,
            prefix: "mega-offline"
        )
        await f.wire.configureRoom(f.largeRoom, head: 500, readThrough: 5, events: latestOfflineEvent, unread: 495)
        await f.wire.resetCounters()

        // Reconnect: prepare() calls beginRoomRecoveryScan, which must force requires_state = 1
        // for authorized .large rooms (and NOT enqueue .standard rooms).
        let reconnectEngine = f.makeEngine()
        try await reconnectEngine.prepare(userID: f.user)

        let queued = try await f.store.databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT room_id, requires_state, priority FROM room_recovery_work").map { row in
                (row["room_id"] as String, row["requires_state"] as Bool, row["priority"] as Int)
            }
        }
        #expect(queued.count == 1)
        #expect(queued.first?.0 == f.largeRoom.rawValue)
        #expect(queued.first?.1 == true)
        #expect(queued.first?.2 == 1)

        // Drive one recovery budget without any 'room_head' personal sync entries.
        let reconnectBudget = try await reconnectEngine.runBudget(userID: f.user, maximumDirectoryPages: 2, maximumRooms: 10)
        #expect(reconnectBudget.directoryPages == 0)
        #expect(reconnectBudget.directoryComplete)
        #expect(reconnectBudget.appliedEventCount == 0)
        #expect(reconnectBudget.updatedSummaryCount == 1)
        #expect(await f.wire.directoryPulls == 0)
        #expect(await f.wire.stateRequestedBatches == [[f.largeRoom]])
        #expect(await f.wire.summaryRequestedBatches == [[f.largeRoom]])
        #expect(await f.wire.contentPulls == 0)

        // Verify unread badge updated to 495 (head = 500, readThrough = 5).
        let unread = try #require(try await f.store.roomUnreadSnapshot(roomIDs: [f.largeRoom])[f.largeRoom])
        #expect(unread.head == 500)
        #expect(unread.serverUnreadCount == 495)
        #expect(unread.displayedUnread == 495)

        // Verify conversation_list_entries preview & sort order promoted largeRoom above standardRoom.
        let refreshedList = try await f.store.conversationListPage(isArchived: false)
        #expect(refreshedList.entries.map(\.roomID) == [f.largeRoom, f.standardRoom])
        let largeEntry = try #require(refreshedList.entries.first)
        #expect(largeEntry.latestVisible?.latest?.sequence == 500)
        #expect(largeEntry.latestVisible?.latest?.preview == "mega-offline-500")

        // Verify unopened mega-group did NOT download full history in background, and recovery work finished cleanly.
        #expect(try await f.store.groupEventCursor(roomID: f.largeRoom) == 0)
        #expect(try await f.store.messages(in: f.largeRoom).isEmpty)
        #expect(try await f.store.databasePool.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM room_recovery_work")
        } == 0)

        await reconnectEngine.stop()
        try await f.store.close()
    }

    @Test("unchanged mega-group finishes roomSyncStates cleanly without invalidating latest_visible or pulling summaries/events")
    func unchangedReadDiffusionRoomFinishesWithZeroExtraRPCs() async throws {
        let f = try await ReadDiffusionFixture.make()
        defer { try? FileManager.default.removeItem(at: f.directory) }

        await f.wire.configureRoom(
            f.largeRoom,
            head: 5,
            readThrough: 5,
            events: try Self.makeMessageEvents(
                roomID: f.largeRoom,
                senderID: f.sender,
                sequences: 1...5,
                baseTimestampMs: 1_750_000_001_000,
                prefix: "mega-steady"
            )
        )
        await f.wire.configureRoom(f.standardRoom, head: 0, readThrough: 0, events: [])

        let initialEngine = f.makeEngine()
        _ = try await initialEngine.runBudget(userID: f.user, maximumDirectoryPages: 2, maximumRooms: 10)
        await initialEngine.stop()

        let cachedBefore = try await f.store.databasePool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT head, preview FROM room_latest_visible WHERE room_id = ?", arguments: [f.largeRoom.rawValue])
            return row.map { ($0["head"] as Int64, $0["preview"] as String?) }
        }
        #expect(cachedBefore?.0 == 5)
        #expect(cachedBefore?.1 == "mega-steady-5")

        await f.wire.resetCounters()

        // Reconnect while largeRoom is still at head == 5.
        let reconnectEngine = f.makeEngine()
        let result = try await reconnectEngine.runBudget(userID: f.user, maximumDirectoryPages: 2, maximumRooms: 10)
        #expect(result.directoryPages == 0)
        #expect(result.appliedEventCount == 0)
        #expect(await f.wire.directoryPulls == 0)
        #expect(await f.wire.stateRequestedBatches == [[f.largeRoom]])
        #expect(await f.wire.summaryPulls == 0)
        #expect(await f.wire.contentPulls == 0)

        // Cached room_latest_visible was preserved without invalidation, and work row was removed.
        let cachedAfter = try await f.store.databasePool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT head, preview FROM room_latest_visible WHERE room_id = ?", arguments: [f.largeRoom.rawValue])
            return row.map { ($0["head"] as Int64, $0["preview"] as String?) }
        }
        #expect(cachedAfter?.0 == 5)
        #expect(cachedAfter?.1 == "mega-steady-5")
        #expect(try await f.store.databasePool.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM room_recovery_work")
        } == 0)

        await reconnectEngine.stop()
        try await f.store.close()
    }

    @Test("live RoomRecoveryRunner polls unopened mega-group on readDiffusionRefreshInterval without restarting directory")
    func liveRunnerPollsUnopenedReadDiffusionRoomWithoutDirectoryRestart() async throws {
        let f = try await ReadDiffusionFixture.make()
        defer { try? FileManager.default.removeItem(at: f.directory) }

        let initialEvents = try Self.makeMessageEvents(
            roomID: f.largeRoom,
            senderID: f.sender,
            sequences: 1...12,
            baseTimestampMs: 1_750_000_001_000,
            prefix: "mega-live"
        )
        await f.wire.configureRoom(f.largeRoom, head: 12, readThrough: 12, events: initialEvents)
        await f.wire.configureRoom(f.standardRoom, head: 0, readThrough: 0, events: [])

        let engine = f.makeEngine(now: Date.init)
        let (changes, changeWriter) = AsyncThrowingStream<AccountRoomChange, Error>.makeStream()
        defer { changeWriter.finish() }
        let personal = ReadDiffusionCompletionDriver(appliedSequence: 2)
        let runner = RoomRecoveryRunner(
            engine: engine,
            source: ReadDiffusionChangeSource(stream: changes),
            personalSync: personal,
            integrityInterval: { 3_600 },
            readDiffusionRefreshInterval: .milliseconds(80)
        )

        let runnerTask = Task { try await runner.run(userID: f.user) }
        do {
            // Wait until initial recovery reaches .live at head = 12.
            let liveDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while true {
                if await engine.phase == .live,
                   (try await f.store.roomUnreadSnapshot(roomIDs: [f.largeRoom])[f.largeRoom]?.head) == 12 {
                    break
                }
                guard ContinuousClock.now < liveDeadline else {
                    Issue.record("Timed out waiting for initial live phase")
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await engine.phase == .live)
            let directoryPullsAtLive = await f.wire.directoryPulls
            #expect(directoryPullsAtLive == 1)
            #expect(await f.wire.contentPulls == 0)

            // Advance unopened mega-group head 12 -> 500 on server with NO account room change or personal sync log entry.
            let updatedEvents = try Self.makeMessageEvents(
                roomID: f.largeRoom,
                senderID: f.sender,
                sequences: 500...500,
                baseTimestampMs: 1_750_000_020_000,
                prefix: "mega-polled"
            )
            await f.wire.configureRoom(f.largeRoom, head: 500, readThrough: 12, events: updatedEvents, unread: 488)

            let pollDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while true {
                let list = try await f.store.conversationListPage(isArchived: false)
                let latestSeq = list.entries.first(where: { $0.roomID == f.largeRoom })?.latestVisible?.latest?.sequence
                if latestSeq == 500,
                   (try await f.store.roomUnreadSnapshot(roomIDs: [f.largeRoom])[f.largeRoom]?.head) == 500 {
                    break
                }
                guard ContinuousClock.now < pollDeadline else {
                    Issue.record("Timed out waiting for live read-diffusion refresh to update head 12 -> 500")
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }

            // Directory was never restarted; unread badge and preview updated to 500 with ZERO GroupEventPullBatch pulls.
            #expect(await f.wire.directoryPulls == directoryPullsAtLive)
            #expect(await f.wire.contentPulls == 0)
            let unread = try #require(try await f.store.roomUnreadSnapshot(roomIDs: [f.largeRoom])[f.largeRoom])
            #expect(unread.head == 500)
            #expect(unread.serverUnreadCount == 488)
            #expect(unread.displayedUnread == 488)

            let list = try await f.store.conversationListPage(isArchived: false)
            let largeEntry = try #require(list.entries.first(where: { $0.roomID == f.largeRoom }))
            #expect(largeEntry.latestVisible?.latest?.sequence == 500)
            #expect(largeEntry.latestVisible?.latest?.preview == "mega-polled-500")
            #expect(try await f.store.groupEventCursor(roomID: f.largeRoom) == 0)
            #expect(try await f.store.messages(in: f.largeRoom).isEmpty)
        } catch {
            runnerTask.cancel()
            _ = await runnerTask.result
            try? await f.store.close()
            throw error
        }

        runnerTask.cancel()
        await #expect(throws: CancellationError.self) { try await runnerTask.value }
        #expect(await engine.phase == .idle)
        try await f.store.close()
    }

    @Test("runBounded refreshes mega-group in background and live runner does not spin when account has zero mega-groups")
    func boundedRefreshAndZeroLargeRoomIdleStability() async throws {
        // Part A: runBounded refreshes an already-discovered .large room when directory_complete == 1.
        let f = try await ReadDiffusionFixture.make()
        defer { try? FileManager.default.removeItem(at: f.directory) }

        let initialEvents = try Self.makeMessageEvents(
            roomID: f.largeRoom,
            senderID: f.sender,
            sequences: 1...3,
            baseTimestampMs: 1_750_000_001_000,
            prefix: "bounded-init"
        )
        await f.wire.configureRoom(f.largeRoom, head: 3, readThrough: 3, events: initialEvents)
        await f.wire.configureRoom(f.standardRoom, head: 0, readThrough: 0, events: [])

        let engine = f.makeEngine()
        let personal = ReadDiffusionCompletionDriver(appliedSequence: 2)
        do {
            let (changes, writer) = AsyncThrowingStream<AccountRoomChange, Error>.makeStream()
            defer { writer.finish() }
            let runner = RoomRecoveryRunner(engine: engine, source: ReadDiffusionChangeSource(stream: changes), personalSync: personal)
            _ = try await runner.runBounded(userID: f.user, maximumPages: 10)
            #expect(try await f.store.roomUnreadSnapshot(roomIDs: [f.largeRoom])[f.largeRoom]?.head == 3)
            #expect(await f.wire.contentPulls == 0)
        }

        let updatedEvents = initialEvents + (try Self.makeMessageEvents(
            roomID: f.largeRoom,
            senderID: f.sender,
            sequences: 4...6,
            baseTimestampMs: 1_750_000_010_000,
            prefix: "bounded-bg"
        ))
        await f.wire.configureRoom(f.largeRoom, head: 6, readThrough: 3, events: updatedEvents, unread: 3)
        await f.wire.resetCounters()

        do {
            let (changes, writer) = AsyncThrowingStream<AccountRoomChange, Error>.makeStream()
            defer { writer.finish() }
            let runner = RoomRecoveryRunner(engine: engine, source: ReadDiffusionChangeSource(stream: changes), personalSync: personal)
            let result = try await runner.runBounded(userID: f.user, maximumPages: 10)
            #expect(result.didCommitNewRecords)
            #expect(await f.wire.directoryPulls == 0)
            #expect(await f.wire.contentPulls == 0)
            #expect(try await f.store.groupEventCursor(roomID: f.largeRoom) == 0)
            #expect(try await f.store.roomUnreadSnapshot(roomIDs: [f.largeRoom])[f.largeRoom]?.displayedUnread == 3)
            let list = try await f.store.conversationListPage(isArchived: false)
            let largeEntry = try #require(list.entries.first(where: { $0.roomID == f.largeRoom }))
            #expect(largeEntry.latestVisible?.latest?.preview == "bounded-bg-6")
        }
        try await f.store.close()

        // Part B: Account with 0 .large rooms does NOT wake or poll on readDiffusionRefreshInterval.
        let standardOnly = try await ReadDiffusionFixture.make(includeLargeRoom: false)
        defer { try? FileManager.default.removeItem(at: standardOnly.directory) }
        await standardOnly.wire.configureRoom(standardOnly.standardRoom, head: 0, readThrough: 0, events: [])

        let standardEngine = standardOnly.makeEngine(now: Date.init)
        let (changes, writer) = AsyncThrowingStream<AccountRoomChange, Error>.makeStream()
        defer { writer.finish() }
        let completionCalls = Mutex(0)
        let countingPersonal = ReadDiffusionCompletionDriver(appliedSequence: 1) {
            completionCalls.withLock { $0 += 1 }
        }
        let idleRunner = RoomRecoveryRunner(
            engine: standardEngine,
            source: ReadDiffusionChangeSource(stream: changes),
            personalSync: countingPersonal,
            integrityInterval: { 3_600 },
            readDiffusionRefreshInterval: .milliseconds(40)
        )
        let idleTask = Task { try await idleRunner.run(userID: standardOnly.user) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await standardEngine.phase != .live {
            guard ContinuousClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await standardOnly.wire.resetCounters()
        let completionsAtLive = completionCalls.withLock { $0 }

        // Sleep across several 40ms intervals: zero state pulls and zero completion loops must occur.
        try await Task.sleep(for: .milliseconds(180))
        #expect(await standardOnly.wire.stateRequestedBatches.isEmpty)
        #expect(completionCalls.withLock { $0 } == completionsAtLive)

        idleTask.cancel()
        await #expect(throws: CancellationError.self) { try await idleTask.value }
        try await standardOnly.store.close()
    }

    @Test("standard to large room profile promotion succeeds and enables read-diffusion recovery while downgrade is rejected")
    func standardToLargeProfilePromotionAndDowngradeRejection() async throws {
        let f = try await ReadDiffusionFixture.make(includeLargeRoom: false)
        defer { try? FileManager.default.removeItem(at: f.directory) }

        #expect(try await f.store.roomProfile(roomID: f.standardRoom)?.capacityClass == .standard)
        let scope = try await f.store.beginRoomRecoveryScan(userID: f.user, now: Date(timeIntervalSince1970: 100))
        #expect(try await f.store.hasAuthorizedReadDiffusionRooms(scope: scope) == false)

        // Promote standardRoom from .standard -> .large via a newer membership_changed event.
        let promotedPayload = try testPersonalSyncPayloadData(projectionKind: "membership", [
            "event_type": "membership_changed",
            "room_id": f.standardRoom.rawValue,
            "title": "Standard Group",
            "owner_user_id": f.sender.rawValue,
            "target_user_id": f.user.rawValue,
            "action": "add",
            "membership_revision": 2,
            "capacity_class": "large",
            "created_at_ms": 1_750_000_000_000,
            "server_created_at_ms": 1_750_000_002_000
        ])
        let promotedRecord = try ClientSyncRecord(
            sequence: 2,
            sourceEventID: .init(uuid: UUID()),
            projectionKind: "membership",
            payload: promotedPayload
        )
        _ = try await f.store.apply(.init(
            generation: 1,
            records: [promotedRecord],
            nextSyncToken: .init("promoted-token"),
            receipt: .init("promoted-receipt"),
            hasMore: false,
            capabilityProfile: "base"
        ))

        #expect(try await f.store.roomProfile(roomID: f.standardRoom)?.capacityClass == .large)
        #expect(try await f.store.hasAuthorizedReadDiffusionRooms(scope: scope) == true)
        let enqueued = try await f.store.scheduleReadDiffusionStateRefresh(
            priority: 1,
            scope: scope,
            now: Date(timeIntervalSince1970: 110)
        )
        #expect(enqueued == 1)

        // Attempting to downgrade .large -> .standard at a newer revision must be rejected.
        let downgradePayload = try testPersonalSyncPayloadData(projectionKind: "membership", [
            "event_type": "membership_changed",
            "room_id": f.standardRoom.rawValue,
            "title": "Standard Group",
            "owner_user_id": f.sender.rawValue,
            "target_user_id": f.user.rawValue,
            "action": "add",
            "membership_revision": 3,
            "capacity_class": "standard",
            "created_at_ms": 1_750_000_000_000,
            "server_created_at_ms": 1_750_000_003_000
        ])
        let downgradeRecord = try ClientSyncRecord(
            sequence: 3,
            sourceEventID: .init(uuid: UUID()),
            projectionKind: "membership",
            payload: downgradePayload
        )
        await #expect(throws: ClientProjectionError.invalidMessagePayload) {
            _ = try await f.store.apply(.init(
                generation: 1,
                records: [downgradeRecord],
                nextSyncToken: .init("downgrade-token"),
                receipt: .init("downgrade-receipt"),
                hasMore: false,
                capabilityProfile: "base"
            ))
        }
        #expect(try await f.store.roomProfile(roomID: f.standardRoom)?.capacityClass == .large)
        try await f.store.close()
    }

    @Test("unchanged periodic live read-diffusion poll makes zero personalSync and zero didPersistProgress calls")
    func unchangedPeriodicLiveReadDiffusionPollAvoidsPersonalSyncAndProgressStorm() async throws {
        let f = try await ReadDiffusionFixture.make()
        defer { try? FileManager.default.removeItem(at: f.directory) }

        let initialEvents = try Self.makeMessageEvents(
            roomID: f.largeRoom,
            senderID: f.sender,
            sequences: 1...5,
            baseTimestampMs: 1_750_000_001_000,
            prefix: "mega-steady-live"
        )
        await f.wire.configureRoom(f.largeRoom, head: 5, readThrough: 5, events: initialEvents)
        await f.wire.configureRoom(f.standardRoom, head: 0, readThrough: 0, events: [])

        let persistedProgressCalls = Mutex<[(RoomID, UInt64)]>([])
        let engine = f.makeEngine(now: Date.init) { roomID, cursor in
            persistedProgressCalls.withLock { $0.append((roomID, cursor)) }
        }
        let (changes, changeWriter) = AsyncThrowingStream<AccountRoomChange, Error>.makeStream()
        defer { changeWriter.finish() }
        let personalSyncCalls = Mutex(0)
        let personal = ReadDiffusionCompletionDriver(appliedSequence: 2) {
            personalSyncCalls.withLock { $0 += 1 }
        }
        let runner = RoomRecoveryRunner(
            engine: engine,
            source: ReadDiffusionChangeSource(stream: changes),
            personalSync: personal,
            integrityInterval: { 3_600 },
            readDiffusionRefreshInterval: .milliseconds(50)
        )

        let runnerTask = Task { try await runner.run(userID: f.user) }
        do {
            let liveDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while true {
                if await engine.phase == .live,
                   (try await f.store.roomUnreadSnapshot(roomIDs: [f.largeRoom])[f.largeRoom]?.head) == 5 {
                    break
                }
                guard ContinuousClock.now < liveDeadline else {
                    Issue.record("Timed out waiting for initial live phase")
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await engine.phase == .live)

            // Reset counters after reaching .live, then let several periodic polls fire while room is unchanged.
            await f.wire.resetCounters()
            persistedProgressCalls.withLock { $0.removeAll() }
            let syncCallsAtLive = personalSyncCalls.withLock { $0 }

            let pollDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while (await f.wire.stateRequestedBatches.count) < 2 {
                guard ContinuousClock.now < pollDeadline else {
                    Issue.record("Timed out waiting for unchanged periodic read-diffusion polls")
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }

            #expect(await engine.phase == .live)
            #expect(await f.wire.stateRequestedBatches.count >= 2)
            #expect(await f.wire.summaryPulls == 0)
            #expect(await f.wire.contentPulls == 0)
            #expect(personalSyncCalls.withLock { $0 } == syncCallsAtLive)
            #expect(persistedProgressCalls.withLock { $0.isEmpty })
        } catch {
            runnerTask.cancel()
            _ = await runnerTask.result
            try? await f.store.close()
            throw error
        }

        runnerTask.cancel()
        await #expect(throws: CancellationError.self) { try await runnerTask.value }
        try await f.store.close()
    }

    @Test("enqueueReadDiffusionStateRefresh preserves future next_attempt_at retry backoff")
    func readDiffusionRefreshPreservesFutureBackoff() async throws {
        let f = try await ReadDiffusionFixture.make()
        defer { try? FileManager.default.removeItem(at: f.directory) }

        let now = Date(timeIntervalSince1970: 1_000)
        let futureBackoff = Date(timeIntervalSince1970: 1_120)
        let scope = try await f.store.beginRoomRecoveryScan(userID: f.user, now: now)

        // Seed a future retry backoff on largeRoom.
        let initialWork = try #require(
            try await f.store.roomRecoveryWork(scope: scope, limit: 10, oldestFirst: false, now: now)
                .first(where: { $0.roomID == f.largeRoom })
        )
        try await f.store.retryRoomRecoveryWork(initialWork, at: futureBackoff)

        // Trigger periodic read-diffusion refresh at `now` (< futureBackoff).
        let enqueued = try await f.store.scheduleReadDiffusionStateRefresh(priority: 1, scope: scope, now: now)
        #expect(enqueued == 1)

        let storedNextAttempt = try await f.store.databasePool.read { db in
            try Double.fetchOne(
                db,
                sql: "SELECT next_attempt_at FROM room_recovery_work WHERE room_id = ?",
                arguments: [f.largeRoom.rawValue]
            )
        }
        #expect(storedNextAttempt == futureBackoff.timeIntervalSince1970)

        // Once time advances past the backoff deadline, scheduling updates next_attempt_at to `later`.
        let later = Date(timeIntervalSince1970: 1_200)
        _ = try await f.store.scheduleReadDiffusionStateRefresh(priority: 1, scope: scope, now: later)
        let refreshedNextAttempt = try await f.store.databasePool.read { db in
            try Double.fetchOne(
                db,
                sql: "SELECT next_attempt_at FROM room_recovery_work WHERE room_id = ?",
                arguments: [f.largeRoom.rawValue]
            )
        }
        #expect(refreshedNextAttempt == later.timeIntervalSince1970)
        try await f.store.close()
    }

    private static func makeMessageEvents(
        roomID: RoomID,
        senderID: UserID,
        sequences: ClosedRange<UInt64>,
        baseTimestampMs: Int64,
        prefix: String
    ) throws -> [ClientGroupEvent] {
        try sequences.map { seq in
            let text = "\(prefix)-\(seq)"
            let payload = try testRoomEventPayloadData([
                "event_type": "message.accepted",
                "room_id": roomID.rawValue,
                "room_sequence": seq,
                "message_id": MessageID(uuid: UUID()).rawValue,
                "message_revision": 1,
                "sender_user_id": senderID.rawValue,
                "text": text,
                "server_created_at_ms": baseTimestampMs + Int64(seq) * 100
            ])
            return try ClientGroupEvent(
                sourceEventID: .init(uuid: UUID()),
                roomSequence: seq,
                projectionKind: "message",
                payload: payload
            )
        }
    }
}

private struct ReadDiffusionFixture {
    let directory: URL
    let store: GRDBLocalSyncStore
    let wire: ReadDiffusionTransportMock
    let user: UserID
    let sender: UserID
    let largeRoom: RoomID
    let standardRoom: RoomID

    static func make(includeLargeRoom: Bool = true) async throws -> Self {
        let user = UserID(uuid: UUID())
        let sender = UserID(uuid: UUID())
        let largeRoom = RoomID(uuid: UUID())
        let standardRoom = RoomID(uuid: UUID())
        let directory = FileManager.default.temporaryDirectory.appending(path: "read-diffusion-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try GRDBLocalSyncStore(
            databaseURL: directory.appending(path: "client.sqlite"),
            installationBinding: .init(value: UUID()),
            userID: user
        )

        var records: [ClientSyncRecord] = []
        var nextSeq: UInt64 = 1
        let standardCreated = try testPersonalSyncPayloadData(projectionKind: "room", [
            "event_type": "room.created",
            "room_id": standardRoom.rawValue,
            "owner_user_id": sender.rawValue,
            "title": "Standard Group",
            "capacity_class": "standard",
            "membership_revision": 1,
            "created_at_ms": 1_750_000_000_000
        ])
        records.append(try ClientSyncRecord(
            sequence: nextSeq,
            sourceEventID: .init(uuid: UUID()),
            projectionKind: "room",
            payload: standardCreated
        ))
        nextSeq += 1

        if includeLargeRoom {
            let largeCreated = try testPersonalSyncPayloadData(projectionKind: "room", [
                "event_type": "room.created",
                "room_id": largeRoom.rawValue,
                "owner_user_id": sender.rawValue,
                "title": "Mega Group",
                "capacity_class": "large",
                "membership_revision": 1,
                "created_at_ms": 1_750_000_000_000
            ])
            records.append(try ClientSyncRecord(
                sequence: nextSeq,
                sourceEventID: .init(uuid: UUID()),
                projectionKind: "room",
                payload: largeCreated
            ))
            nextSeq += 1
        }

        let appliedSeq = nextSeq - 1
        _ = try await store.apply(.init(
            generation: 1,
            records: records,
            nextSyncToken: .init("seed-token"),
            receipt: .init("seed-receipt"),
            hasMore: false,
            capabilityProfile: "base"
        ))
        try await store.databasePool.write { db in
            try db.execute(
                sql: "UPDATE sync_cursor SET server_acknowledged_sequence = ?, pending_ack_receipt = NULL, pending_ack_sequence = NULL WHERE singleton = 1",
                arguments: [Int64(appliedSeq)]
            )
            // Start from clean recovery work so the test exercises directory/reconnect discovery explicitly.
            try db.execute(sql: "DELETE FROM room_recovery_work")
        }

        let directoryRooms = includeLargeRoom ? [standardRoom, largeRoom] : [standardRoom]
        let wire = ReadDiffusionTransportMock(directoryRooms: directoryRooms)
        return .init(
            directory: directory,
            store: store,
            wire: wire,
            user: user,
            sender: sender,
            largeRoom: largeRoom,
            standardRoom: standardRoom
        )
    }

    func makeEngine(
        now: @escaping @Sendable () -> Date = { .init(timeIntervalSince1970: 100) },
        didPersistProgress: @escaping @Sendable (RoomID, UInt64) async throws -> Void = { _, _ in }
    ) -> RoomRecoveryEngine {
        RoomRecoveryEngine(
            transport: wire,
            latestVisible: wire,
            store: store,
            groupEvents: GroupEventSyncEngine(transport: wire, store: store),
            now: now,
            didPersistProgress: didPersistProgress
        )
    }
}

private actor ReadDiffusionTransportMock: ClientRoomRecoveryTransport, ClientGroupEventTransport, ClientRoomLatestVisibleTransport {
    struct RoomStateSnapshot {
        var head: UInt64
        var readThrough: UInt64
        var events: [ClientGroupEvent]
        var unread: UInt64 = 0
    }

    nonisolated let epoch = UUID()
    private let directoryRooms: [RoomID]
    private var rooms: [RoomID: RoomStateSnapshot] = [:]

    private(set) var directoryPulls = 0
    private(set) var stateRequestedBatches: [[RoomID]] = []
    private(set) var summaryRequestedBatches: [[RoomID]] = []
    private(set) var summaryPulls = 0
    private(set) var contentPulls = 0

    init(directoryRooms: [RoomID]) {
        self.directoryRooms = directoryRooms
    }

    func configureRoom(_ roomID: RoomID, head: UInt64, readThrough: UInt64, events: [ClientGroupEvent], unread: UInt64 = 0) {
        rooms[roomID] = .init(head: head, readThrough: readThrough, events: events, unread: unread)
    }

    func resetCounters() {
        directoryPulls = 0
        stateRequestedBatches.removeAll()
        summaryRequestedBatches.removeAll()
        summaryPulls = 0
        contentPulls = 0
    }

    func startAccountRoomChanges() throws -> UUID { epoch }

    func userRoomDirectory(cursor: String?, pageSize: Int) async throws -> ClientUserRoomPage {
        directoryPulls += 1
        let entries = try directoryRooms.map {
            try ClientUserRoomEntry(roomID: $0, kind: .group, viewerMembershipRevision: 1, ownerEpoch: 1)
        }
        return try .init(rooms: entries, nextCursor: nil, topologyGeneration: "gen-1")
    }

    func roomSyncStates(roomIDs: [RoomID]) async throws -> [RoomID: ClientRoomStateResult] {
        stateRequestedBatches.append(roomIDs)
        return try Dictionary(uniqueKeysWithValues: roomIDs.map { roomID in
            let info = rooms[roomID] ?? .init(head: 0, readThrough: 0, events: [])
            let state = try RoomSynchronizationState(
                roomID: roomID,
                ownerEpoch: 1,
                viewerMembershipRevision: 1,
                head: info.head,
                trimmedThrough: 0,
                readThrough: info.readThrough,
                latestOwnMessageSequence: 0, unreadCount: info.unread
            )
            return (roomID, .state(state))
        })
    }

    func latestVisible(roomIDs: [RoomID]) throws -> [RoomID: ClientRoomLatestVisibleResult] {
        summaryPulls += 1
        summaryRequestedBatches.append(roomIDs)
        return try Dictionary(uniqueKeysWithValues: roomIDs.map { roomID in
            let info = rooms[roomID] ?? .init(head: 0, readThrough: 0, events: [])
            let latestMessage: RoomLatestVisible.Message?
            if let lastEvent = info.events.last(where: { $0.roomSequence <= info.head }) {
                let wire = try ClientWirePayloadDecoder.decodeRoomPayload(lastEvent.payload)
                let msg = wire.messageAccepted
                latestMessage = try .init(
                    id: MessageID(wireBytes: msg.messageID),
                    senderID: UserID(wireBytes: msg.senderUserID),
                    sequence: lastEvent.roomSequence,
                    revision: msg.messageRevision,
                    preview: msg.text,
                    mediaCount: 0,
                    createdAt: Date(timeIntervalSince1970: Double(msg.serverCreatedAtMs) / 1_000.0)
                )
            } else {
                latestMessage = nil
            }
            let snapshot = try RoomLatestVisible(
                roomID: roomID,
                ownerEpoch: 1,
                membershipRevision: 1,
                head: info.head,
                latest: latestMessage
            )
            return (roomID, .snapshot(snapshot))
        })
    }

    func pullGroupEvents(roomID: RoomID, afterRoomSequence: UInt64, pageSize: Int) async throws -> ClientGroupEventPage {
        contentPulls += 1
        let info = rooms[roomID] ?? .init(head: 0, readThrough: 0, events: [])
        let events = info.events.filter { $0.roomSequence > afterRoomSequence && $0.roomSequence <= info.head }
        return try ClientGroupEventPage(
            roomID: roomID,
            events: events,
            nextRoomSequence: info.head,
            hasMore: false,
            logTrimmedThroughRoomSequence: 0
        )
    }
}

private struct ReadDiffusionCompletionDriver: SyncDriving {
    let appliedSequence: UInt64
    var onSynchronize: (@Sendable () -> Void)? = nil

    func synchronizeUntilCaughtUp() async throws -> SyncCycleResult {
        onSynchronize?()
        return .synchronized(appliedThrough: appliedSequence, hasMore: false)
    }

    func completePendingReset() async throws {
        throw RealtimeTransportError.unexpectedResponse
    }
}

private struct ReadDiffusionChangeSource: AccountRoomChangeSource {
    let stream: AsyncThrowingStream<AccountRoomChange, Error>
    func nextAccountRoomChange() async throws -> AccountRoomChange {
        var iterator = stream.makeAsyncIterator()
        guard let value = try await iterator.next() else { throw CancellationError() }
        return value
    }
}
