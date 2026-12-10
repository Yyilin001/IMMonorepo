import Foundation
import IMCore
import IMRealtimeProtocol
import GRDB
import Testing
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

@Suite("Account-local profile display", .timeLimit(.minutes(1)))
struct LocalProfileDisplayTests {
    @Test("群头像仅在本地仍有群权限、版本有效时可复用")
    func groupThumbnailVisibility() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let room = RoomID(uuid: UUID()), media = MediaID(uuid: UUID())
        let state = try GroupAvatarState(roomID: room, mediaID: media, revision: 1)
        try f.journal.saveGroupAvatar(room, state: state)
        #expect(try await f.store.localGroupAvatarID(room) == nil)
        try await f.store.databasePool.write { db in
            try db.execute(sql: """
                INSERT INTO room_profile_projections(room_id,source_event_id,title,owner_user_id,capacity_class,created_at,is_group_event_authorized)
                VALUES (?, ?, 'Group', ?, 'standard', 1, 1)
                """, arguments: [room.rawValue, UUID().uuidString, f.actor.rawValue])
        }
        #expect(try await f.store.localGroupAvatarID(room) == media)
        #expect(try await f.store.localGroupAvatarIDs()[room] == media)
        try await f.store.databasePool.write { db in
            try db.execute(sql: "INSERT INTO group_avatar_invalidations VALUES (?, 2, 2, 0, 'event', zeroblob(32))",
                           arguments: [room.rawValue])
        }
        #expect(try await f.store.localGroupAvatarID(room) == nil)
        #expect(try await f.store.localGroupAvatarIDs()[room] == nil)
        try f.journal.saveGroupAvatar(room, state: GroupAvatarState(roomID: room, mediaID: media, revision: 2))
        #expect(try await f.store.localGroupAvatarID(room) == media)
        try f.journal.saveGroupAvatar(room, state: nil)
        #expect(try await f.store.localGroupAvatarID(room) == nil)
        try await f.store.close()
    }

    @Test("本地联系人和私聊首次读取共享身份，拒绝展示后不从本地关系恢复")
    func directoryBeforeOnlinePresentation() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let user = f.key.userID, room = RoomID(uuid: UUID()), media = MediaID(uuid: UUID())
        let contact = ProfileViewLookupKey(userID: user, context: .relationship)
        let identity = try PublicIdentity(userID: user, handle: .init("local_user"), displayName: "本地联系人", accountKind: .regular)
        try await f.store.cacheDirectRoomIdentity(roomID: room, publicIdentity: identity, roomCreatedAt: .now)
        try await f.store.databasePool.write { db in
            try db.execute(sql: "INSERT INTO relationship_projections VALUES (?, 'accepted', NULL, 1)", arguments: [user.rawValue])
        }
        let initial = try f.journal.load()
        #expect(initial.value(for: f.key)?.identity == identity)
        #expect(initial.value(for: contact)?.identity == identity)
        let rev = try #require(ProfileRevision(rawValue: 2))
        try await f.store.saveProfileView(.init(userID: user, publicIdentity: identity, avatar: .init(mediaID: media),
            state: .active, revision: rev, visibilityRevision: rev))
        let repository = f.repository(Reader(actor: f.actor, device: f.device))
        let local = try await repository.restoreLocalDisplay()
        #expect(local.avatarMediaID(for: contact) == media)
        #expect(local.avatarMediaID(for: f.key) == media)
        let unrelated = ProfileViewLookupKey(userID: user, context: .room(.init(uuid: UUID())))
        #expect(local.value(for: unrelated) == nil)
        #expect(local.avatarMediaID(for: unrelated) == nil)
        try f.journal.deny(contact)
        let denied = try await repository.restoreLocalDisplay()
        #expect(denied.value(for: contact) == nil)
        #expect(denied.avatarMediaID(for: contact) == nil)
        #expect(denied.value(for: f.key)?.identity == identity)
        try f.journal.deny(f.key, globally: true)
        #expect(try f.journal.load().value(for: f.key) == nil)
        await repository.close()
        try await f.store.close()
    }

    @Test("同版本旧范围缺少头像时，恢复目录仍保留私聊已确认的头像")
    func legacyScopeCannotOverwriteAvatar() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let repository = f.repository(Reader(actor: f.actor, device: f.device))
        let page = await repository.activate()
        let contact = ProfileViewLookupKey(userID: f.key.userID, context: .relationship)
        _ = try await repository.presentation(for: contact, activation: page)
        _ = try await repository.presentation(for: f.key, activation: page)
        let media = MediaID(uuid: UUID())
        // 模拟升级后仅私聊和用户资料已更新，联系人仍是缺少头像字段的旧记录。
        try await f.store.databasePool.write { db in
            try db.execute(sql: """
                UPDATE local_profile_display
                SET value_json = CAST(json_set(CAST(value_json AS TEXT), '$.avatarMediaID',
                    json_object('rawValue', ?)) AS BLOB)
                WHERE lookup_key LIKE 'basic:%' OR lookup_key LIKE '%directConversation%'
                """, arguments: [media.rawValue])
        }
        let snapshot = try await repository.restoreLocalDisplay()
        #expect(snapshot.avatarMediaID(for: f.key) == media)
        #expect(snapshot.avatarMediaID(for: contact) == nil)
        // 即使只剩旧范围记录，也不能用它覆盖已确认的用户资料。
        let partial = LocalProfileDisplaySnapshot(records: snapshot.records.filter { $0.key == contact }, basics: snapshot.basics)
        #expect(partial.basics[f.key.userID]?.avatarMediaID == media)
        await repository.close()
        try await f.store.close()
    }

    @Test func expiredLeaseAndPageReentryKeepNamesButNeverKeepByteAuthority() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device, lifetime: 0.1)
        let repository = f.repository(reader)
        let activation = await repository.activate()
        _ = try await repository.presentation(for: f.key, activation: activation)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await repository.cachedSnapshot(for: f.key, activation: activation) == nil)
        #expect(try await repository.restoreLocalDisplay().value(for: f.key)?.name == "Original")
        await repository.deactivate(activation)
        await repository.close()
        await reader.setOffline()
        let restored = f.repository(reader)
        let local = try await restored.restoreLocalDisplay()
        #expect(local.value(for: f.key)?.name == "Original")
        #expect(local.value(for: .init(userID: f.key.userID, context: .relationship))?.name == "Original")
        #expect(await reader.calls == 1)
        let next = await restored.activate()
        #expect(await restored.cachedSnapshot(for: f.key, activation: next) == nil)
        await restored.close(); try await f.store.close()
    }

    @Test func ownRemarksShareAcrossContactScreensButGroupNicknamesStayInTheirRoom() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device)
        let repository = f.repository(reader), activation = await repository.activate()
        let room = RoomID(uuid: UUID()), otherRoom = RoomID(uuid: UUID())
        let groupKey = ProfileViewLookupKey(userID: f.key.userID, context: .room(room))
        let contactKey = ProfileViewLookupKey(userID: f.key.userID, context: .relationship)
        await reader.setNames(alias: "My remark", nickname: "Group nickname")
        _ = try await repository.presentation(for: groupKey, activation: activation)
        _ = try await repository.presentation(for: contactKey, activation: activation)
        let local = try await repository.restoreLocalDisplay()
        #expect(local.value(for: groupKey)?.name == "Group nickname")
        #expect(local.value(for: contactKey)?.name == "My remark")
        #expect(local.value(for: f.key)?.name == "My remark")
        #expect(local.value(for: .init(userID: f.key.userID, context: .room(otherRoom)))?.name == "Original")
        let json = try await f.store.databasePool.read { db in
            try Data.fetchAll(db, sql: "SELECT value_json FROM local_profile_display WHERE value_json IS NOT NULL")
        }.map { String(decoding: $0, as: UTF8.self) }.joined()
        #expect(!json.contains("validUntil") && !json.contains("lease") && !json.contains("https://"))
        await repository.close(); try await f.store.close()
    }

    @Test func contextDenialSurvivesRestartWithoutRevokingAnotherContext() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device), repository = f.repository(Reader(actor: f.actor, device: f.device))
        let activation = await repository.activate()
        _ = try await repository.presentation(for: f.key, activation: activation)
        let other = ProfileViewLookupKey(userID: f.key.userID, context: .relationship)
        _ = try await repository.presentation(for: other, activation: activation)
        await repository.close()
        await reader.deny(f.key)
        let denying = f.repository(reader), page = await denying.activate()
        #expect(try await denying.presentation(for: f.key, activation: page) == nil)
        let snapshot = try await denying.restoreLocalDisplay()
        #expect(snapshot.value(for: f.key) == nil)
        #expect(snapshot.value(for: other)?.name == "Original")
        await denying.close()
        let restored = f.repository(reader), restoredSnapshot = try await restored.restoreLocalDisplay()
        #expect(restoredSnapshot.value(for: f.key) == nil)
        #expect(restoredSnapshot.value(for: other)?.name == "Original")
        await restored.close(); try await f.store.close()
    }

    @Test func contextDenialCannotRollOtherScreensBackToAnOlderNameOrRemark() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device), repository = f.repository(reader)
        let page = await repository.activate()
        _ = try await repository.presentation(for: f.key, activation: page)
        let contact = ProfileViewLookupKey(userID: f.key.userID, context: .relationship)
        await reader.setRevision(2)
        await reader.setNames(alias: "Latest remark", nickname: nil)
        _ = try await repository.presentation(for: contact, activation: page)
        #expect(try await repository.restoreLocalDisplay().value(for: f.key)?.name == "Latest remark")
        await repository.close()
        try f.journal.deny(contact)
        let local = try f.journal.load()
        #expect(local.value(for: contact) == nil)
        #expect(local.value(for: f.key)?.name == "Latest remark")
        #expect(local.value(for: f.key)?.identity.displayName == "Updated")
        try await f.store.close()
    }

    @Test func hiddenProjectionAtomicallyPurgesFactsAndRejectsLateOldHTTP() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device), repository = f.repository(Reader(actor: f.actor, device: f.device))
        let page = await repository.activate()
        _ = try await repository.presentation(for: f.key, activation: page)
        let old = try #require(try await repository.restoreLocalDisplay().records[f.key])
        try await f.store.databasePool.write { db in
            try db.execute(sql: "INSERT INTO profile_invalidations VALUES(?,2,'hidden',?)", arguments: [f.key.userID.rawValue, Date().timeIntervalSince1970])
        }
        #expect(try f.journal.load().value(for: f.key) == nil)
        #expect(throws: ProfilePresentationError.staleResponse) { try f.journal.save(old) }
        #expect(try f.journal.load().value(for: .init(userID: f.key.userID, context: .relationship)) == nil)
        await repository.close()
        await reader.setRevision(3)
        let fresh = f.repository(reader), freshPage = await fresh.activate()
        _ = try await fresh.presentation(for: f.key, activation: freshPage)
        #expect(try await fresh.restoreLocalDisplay().value(for: f.key)?.name == "Updated")
        await fresh.close(); try await f.store.close()
    }

    @Test func unscopedProfileFactsNeverPopulateDisplayAndClearCannotReimportThem() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let rev = try #require(ProfileRevision(rawValue: 1))
        try await f.store.saveProfileView(.init(userID: f.key.userID, publicIdentity: .init(userID: f.key.userID,
            handle: .init("unscoped"), displayName: "Unscoped local fact", accountKind: .regular), avatar: nil,
            state: .active, revision: rev, visibilityRevision: rev))
        #expect(try f.journal.load().value(for: f.key) == nil)
        let repository = f.repository(Reader(actor: f.actor, device: f.device))
        let page = await repository.activate()
        _ = try await repository.presentation(for: f.key, activation: page)
        #expect(try f.journal.load().value(for: f.key)?.name == "Original")
        await repository.close()
        try await f.store.clearLocalProfileDisplays()
        #expect(try f.journal.load().value(for: f.key) == nil)
        #expect(try await f.store.profileView(userID: f.key.userID)?.publicIdentity?.displayName == "Unscoped local fact")
        await #expect(throws: ProfilePresentationError.inactive) {
            try await f.store.localProfileDisplayJournal(accountID: .init(uuid: UUID()))
        }
        try await f.store.close()
    }

    @Test func lateSecurityInvalidationCannotEraseNewerAcceptedDisplayOrIdentity() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device), repository = f.repository(reader)
        await reader.setRevision(3)
        let page = await repository.activate()
        let accepted = try #require(try await repository.presentation(for: f.key, activation: page))
        let room = RoomID(uuid: UUID())
        try await f.store.saveProfileView(accepted.view)
        try await f.store.cacheDirectRoomIdentity(roomID: room, publicIdentity: #require(accepted.view.publicIdentity),
            roomCreatedAt: Date(timeIntervalSince1970: 1000))
        _ = try await f.store.apply(invalidationBatch(f.key.userID, revision: 2))
        #expect(try f.journal.load().value(for: f.key)?.name == "Updated")
        #expect(try await f.store.directRoomIdentities().map(\.roomID) == [room])
        await repository.close(); try await f.store.close()
    }

    @Test func lateInvalidationWithoutUnscopedProfileCannotEraseNewerDisplay() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device), repository = f.repository(reader)
        await reader.setRevision(3)
        let page = await repository.activate()
        _ = try await repository.presentation(for: f.key, activation: page)
        #expect(try await f.store.profileView(userID: f.key.userID) == nil)
        _ = try await f.store.apply(invalidationBatch(f.key.userID, revision: 2))
        #expect(try f.journal.load().value(for: f.key)?.name == "Updated")
        await repository.close(); try await f.store.close()
    }

    @Test(arguments: [false, true])
    func snapshotSecurityInvalidationTakesEffectOnlyAtActivation(newerReadAfterPreparation: Bool) async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device), repository = f.repository(reader)
        let activation = await repository.activate()
        _ = try await repository.presentation(for: f.key, activation: activation)
        let old = try #require(try f.journal.load().records[f.key])
        let record = try #require(try invalidationBatch(f.key.userID, revision: 2).records.first)
        let reset = try ClientResetRequired(snapshotID: .init("display-security-snapshot"), generation: 2,
            baseSequence: 1, expiresAt: .distantFuture)
        let page = try SnapshotProjectionV3Page(items: [.init(
            key: .init(projectionKind: record.projectionKind, entityKey: f.key.userID.rawValue),
            sourceEventID: record.sourceEventID, sequence: 1, payload: record.payload)])
        let payload = try SnapshotProjectionV3Codec.encode(page), digest = SnapshotV3Digest.page(payload)
        let initial = SnapshotV3Digest.initial(baseSequence: 1, capabilityProfile: "base")
        let root = SnapshotV3Digest.next(previous: initial, pageIndex: 0, pageDigest: digest,
            firstKey: page.firstKey, lastKey: page.lastKey, itemCount: 1)
        let manifest = try ClientSnapshotManifest(reset: reset, rootDigest: root, pageCount: 1, totalItems: 1,
            totalBytes: UInt64(payload.count), nextSyncToken: .init("display-snapshot-next"),
            receipt: .init("display-snapshot-receipt"), capabilityProfile: "base")
        try await f.store.beginReset(reset)
        try await f.store.beginSnapshotImport(manifest, initialDigest: initial)
        try await f.store.applySnapshotPage(.init(index: 0, digest: digest, firstKey: page.firstKey,
            lastKey: page.lastKey, itemCount: 1, payload: payload), for: manifest)
        try await f.store.prepareSnapshotActivation(manifest)
        #expect(try f.journal.load().value(for: f.key)?.name == "Original")
        // An independent HTTP read can finish between preparation and ACK.
        // Its newer fact must survive the later activation of an older floor.
        if newerReadAfterPreparation {
            await reader.setRevision(3)
            let fresh = f.repository(reader), page = await fresh.activate()
            _ = try await fresh.presentation(for: f.key, activation: page)
            await fresh.close()
        }
        try await f.store.activateAcknowledgedSnapshot(manifest)
        #expect(try f.journal.load().value(for: f.key)?.name == (newerReadAfterPreparation ? "Updated" : nil))
        #expect(throws: ProfilePresentationError.staleResponse) { try f.journal.save(old) }
        await repository.close(); try await f.store.close()
    }

    private func invalidationBatch(_ user: UserID, revision: UInt64) throws -> ClientSyncBatch {
        var wire = IMPersonalSyncPayload()
        wire.profileInvalidation.userID = try user.requireWireBytes()
        wire.profileInvalidation.minimumProfileRevision = revision
        wire.profileInvalidation.profileState = .hidden
        return try .init(generation: 1, records: [.init(sequence: 1, sourceEventID: .init(uuid: UUID()),
            projectionKind: "profile_invalidation", payload: wire.serializedDeterministicData())],
            nextSyncToken: .init("security-next"), receipt: .init("security-receipt"),
            hasMore: false, capabilityProfile: "base")
    }

    @Test func securityFloorSurvivesNewContentUnavailableResultAndCacheClear() async throws {
        let f = try await Fixture(); defer { try? FileManager.default.removeItem(at: f.directory) }
        let reader = Reader(actor: f.actor, device: f.device), repository = f.repository(reader)
        let page = await repository.activate()
        let old = try #require(try await repository.presentation(for: f.key, activation: page))
        let oldDisplay = try #require(LocalProfileDisplay(old))
        _ = try await f.store.apply(invalidationBatch(f.key.userID, revision: 2))
        await reader.setRevision(3)
        let newRepository = f.repository(reader), newPage = await newRepository.activate()
        let fresh = try #require(try await newRepository.presentation(for: f.key, activation: newPage))
        try await f.store.saveProfileView(fresh.view)
        try await f.store.applyProfileViewResults([.unavailable(key: f.key)])
        try await f.store.clearLocalProfileDisplays()
        let reset = try ClientResetRequired(snapshotID: .init("retain-security-floor"), generation: 2,
            baseSequence: 1, expiresAt: .distantFuture)
        let digest = SnapshotV3Digest.initial(baseSequence: 1, capabilityProfile: "base")
        let manifest = try ClientSnapshotManifest(reset: reset, rootDigest: digest, pageCount: 0, totalItems: 0,
            totalBytes: 0, nextSyncToken: .init("floor-snapshot-next"), receipt: .init("floor-snapshot-receipt"), capabilityProfile: "base")
        try await f.store.beginReset(reset)
        try await f.store.beginSnapshotImport(manifest, initialDigest: digest)
        try await f.store.prepareSnapshotActivation(manifest)
        try await f.store.activateAcknowledgedSnapshot(manifest)
        #expect(throws: ProfilePresentationError.staleResponse) { try f.journal.save(oldDisplay) }
        await #expect(throws: ClientProjectionError.invalidMessagePayload) {
            try await f.store.saveProfileView(old.view)
        }
        #expect(try await f.store.profileView(userID: f.key.userID) == nil)
        #expect(try f.journal.load().value(for: f.key) == nil)
        await newRepository.close(); await repository.close(); try await f.store.close()
        let restarted = try GRDBLocalSyncStore(databaseURL: f.directory.appending(path: "IM.sqlite"),
            installationBinding: f.binding, userID: f.actor)
        let journal = try await restarted.localProfileDisplayJournal(accountID: f.actor)
        #expect(throws: ProfilePresentationError.staleResponse) { try journal.save(oldDisplay) }
        try await restarted.close()
    }

    private struct Fixture {
        let actor = UserID(uuid: UUID()), device = DeviceID(uuid: UUID())
        let binding = LocalInstallationBinding(value: UUID())
        let directory: URL, store: GRDBLocalSyncStore, journal: LocalProfileDisplayJournal
        let key = ProfileViewLookupKey(userID: .init(uuid: UUID()), context: .directConversation)
        init() async throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "local-profile-\(UUID())")
            store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "IM.sqlite"),
                installationBinding: binding, userID: actor)
            journal = try await store.localProfileDisplayJournal(accountID: actor)
        }
        func repository(_ reader: Reader) -> ProfilePresentationRepository {
            .init(actorUserID: actor, deviceID: device, reader: reader, localDisplayJournal: journal)
        }
    }
    private actor Reader: ProfilePresentationReading {
        let actor: UserID, device: DeviceID, lifetime: TimeInterval
        var calls = 0, revision: UInt64 = 1
        var offline = false, denied: Set<ProfileViewLookupKey> = []
        var alias: String?, nickname: String?
        init(actor: UserID, device: DeviceID, lifetime: TimeInterval = 300) { self.actor = actor; self.device = device; self.lifetime = lifetime }
        func setOffline() { offline = true }
        func deny(_ key: ProfileViewLookupKey) { denied.insert(key) }
        func setNames(alias: String?, nickname: String?) { self.alias = alias; self.nickname = nickname }
        func setRevision(_ value: UInt64) { revision = value }
        func readPresentations(_ keys: [ProfileViewLookupKey]) throws -> ProfilePresentationBatch {
            calls += 1
            if offline { throw URLError(.notConnectedToInternet) }
            let now = Date(), rev = try #require(ProfileRevision(rawValue: revision))
            var values: [ProfileViewLookupKey: AuthorizedProfilePresentation] = [:]
            for key in keys where !denied.contains(key) {
                let view = try ProfileView(userID: key.userID, publicIdentity: .init(userID: key.userID,
                    handle: .init("local_user"), displayName: revision == 1 ? "Original" : "Updated", accountKind: .regular),
                    avatar: nil, state: .active, revision: rev, visibilityRevision: rev)
                let member: GroupMemberPresentation? = if case .room(let room) = key.context {
                    try .init(roomID: room, userID: key.userID, groupNickname: nickname, revision: rev)
                } else { nil }
                let contactAlias: ContactAlias? = if key.context == .relationship {
                    try .init(ownerUserID: actor, targetUserID: key.userID, remarkName: alias, revision: rev)
                } else { nil }
                values[key] = try .init(view: view, lease: .init(actorUserID: actor, deviceID: device, key: key,
                    profileRevision: rev, visibilityRevision: rev, contextRevision: revision, observedAt: now,
                    validUntil: now.addingTimeInterval(lifetime)), groupMember: member, contactAlias: contactAlias)
            }
            return .init(presentations: values, unavailable: Set(keys).intersection(denied), serverNow: now)
        }
    }
}
