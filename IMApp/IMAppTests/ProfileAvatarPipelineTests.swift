import CryptoKit
import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
import UIKit
import SwiftUI
import Observation
import os
@testable import IMApp

@MainActor
@Suite("Profile avatar pixels and display authority", .timeLimit(.minutes(1)))
struct ProfileAvatarPipelineTests {
    @Test("重新打开数据库后离线显示头像，明确拒绝后移除，退出清理缩略图")
    func offlineAvatarAfterRestart() async throws {
        let f = try await ProfilePipelineFixture(directPeer: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let binding = LocalInstallationBinding(value: UUID()), url = f.root.appending(path: "display.sqlite")
        func open(_ store: GRDBLocalSyncStore, _ thumbnails: LocalMediaThumbnailCache) async throws -> AvatarPipeline {
            let journal = try await store.localProfileDisplayJournal(accountID: f.actor)
            let pipeline = AvatarPipeline(
                profiles: .init(actorUserID: f.actor, deviceID: f.device, reader: f.reader, localDisplayJournal: journal),
                groups: .init(actorUserID: f.actor, deviceID: f.device, reader: NoProfileByteIO(), minimumRevision: { _ in 0 }),
                files: f.files.downloader, thumbnails: thumbnails, localStore: store)
            try await pipeline.prepareLocalDisplay()
            return pipeline
        }
        let store = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: f.actor)
        let relationship = try ClientSyncRecord(sequence: 1, sourceEventID: .init(UUID().uuidString),
            projectionKind: "relationship", payload: testPersonalSyncPayloadData(projectionKind: "relationship", [
                "target_user_id": f.key.userID.rawValue, "state": "accepted", "updated_at_ms": 1_750_000_000_000
            ]))
        _ = try await store.apply(.init(generation: 1, records: [relationship], nextSyncToken: .init("friend"),
            receipt: .init("friend-receipt"), hasMore: false, capabilityProfile: "base"))
        let firstCache = LocalMediaThumbnailCache(directories: [f.root])
        let first = try await open(store, firstCache)
        let page = await first.profiles.activate()
        let initial = try await first.snapshot(key: f.key, activation: page, pixels: 192)
        #expect(initial?.image != nil)
        await first.close(); await firstCache.close(); try await store.close()

        await f.reader.setOffline()
        let reopened = try GRDBLocalSyncStore(databaseURL: url, installationBinding: binding, userID: f.actor)
        let cache = LocalMediaThumbnailCache(directories: [f.root])
        let pipeline = try await open(reopened, cache)
        let id = try #require(pipeline.localDisplay?.avatarMediaID(for: f.key))
        let scope = AuthorPresentationPageScope(context: .list(UUID()))
        let running = Task { await scope.run(pipeline: pipeline) }
        defer { running.cancel() }
        try await waitForProfilePage { scope.activation != nil }
        let node = pipeline.users.node(for: f.key, scope: scope, pipeline: pipeline, pixels: 96)
        // 不启动行任务、不等待下一帧，首次读取就必须有本地头像和名字。
        #expect(node.image != nil)
        #expect(node.nickname != nil)
        let anotherPage = AuthorPresentationPageScope(context: .list(UUID()))
        let contact = ProfileViewLookupKey(userID: f.key.userID, context: .relationship)
        let other = pipeline.users.node(for: contact, scope: anotherPage, pipeline: pipeline, pixels: 48)
        #expect(other.nickname == node.nickname)
        #expect(other.image?.image === node.image?.image)
        let visible = Task { await node.observe(pixels: 96) }
        defer { visible.cancel() }
        try await waitForProfilePage { node.image != nil }
        #expect(node.localImage != nil)
        await f.reader.rejectOnline()
        await pipeline.projectionsChanged(.subjects(users: [f.key.userID.rawValue], rooms: []))
        try await waitForProfilePage { node.image == nil && node.nickname == nil }
        visible.cancel(); await visible.value
        running.cancel(); await running.value
        await pipeline.close(); await cache.close()
        #expect(try await reopened.cachedLocalProfileDisplay(accountID: f.actor).avatarMediaID(for: f.key) == nil)
        try await reopened.clearLocalProfileDisplays()
        #expect(try await reopened.localAvatarThumbnail(id) == nil)
        try await reopened.close(); try await f.files.close()
    }

    @Test("授权到期和断网均保留已保存的本地头像", arguments: [false, true])
    func visibleAvatarRenewal(offline: Bool) async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await f.reader.removeDownloadPlan()
        await f.reader.shortenFirstLease(to: 1.6)
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        try await pipeline.prepareLocalDisplay()
        let scope = AuthorPresentationPageScope(context: .list(UUID()))
        let running = Task { await scope.run(pipeline: pipeline) }
        defer { running.cancel() }
        try await waitForProfilePage { scope.activation != nil }
        let node = pipeline.users.node(for: f.key, scope: scope, pipeline: pipeline, pixels: 96)
        let row = Task { await node.observe(pixels: 96) }
        defer { row.cancel() }
        // Local pixels can be visible before the first online lease is published.
        // Start the expiry check only after both facts have arrived.
        try await waitForProfilePage {
            node.image != nil && scope.cachedSnapshot(key: f.key, pixels: 96, pipeline: pipeline) != nil
        }
        let old = try #require(scope.cachedSnapshot(key: f.key, pixels: 96, pipeline: pipeline)?.deadline)
        if offline { await f.reader.setOffline() }
        try #require(old < ContinuousClock.now + .seconds(3))
        var gap = false
        while ContinuousClock.now < old + .milliseconds(150) {
            if node.image == nil { gap = true }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!gap)
        #expect(node.image != nil)
        if !offline {
            let renewed = try #require(scope.cachedSnapshot(key: f.key, pixels: 96, pipeline: pipeline))
            #expect(renewed.deadline > old)
            #expect(await f.reader.calls == 2)
        }
        row.cancel(); await row.value
        running.cancel(); await running.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("同一页的消息共享作者、图片和可见登记，最后一行离开前仍响应改名和撤权")
    func sharedAuthor() async throws {
        let f = try await ProfilePipelineFixture(directPeer: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        try await pipeline.prepareLocalDisplay()
        let scope = AuthorPresentationPageScope(context: .list(UUID()))
        let running = Task { await scope.run(pipeline: pipeline) }
        defer { running.cancel() }
        try await waitForProfilePage { scope.activation != nil }
        let node = pipeline.users.node(for: f.key, scope: scope, pipeline: pipeline, pixels: 96)
        #expect(pipeline.users.node(for: f.key, scope: scope, pipeline: pipeline, pixels: nil) === node)
        let other = ProfileViewLookupKey(userID: f.key.userID, context: .room(.init(uuid: UUID())))
        #expect(pipeline.users.node(for: other, scope: scope, pipeline: pipeline, pixels: 96) !== node)
        let rows = (0..<600).map { _ in Task { await node.observe(pixels: 96) } }
        defer { rows.forEach { $0.cancel() } }
        try await waitForProfilePage { node.image != nil && node.nickname == "Original" }
        #expect(await pipeline.profiles.diagnostics().visibleRows == 2) // 可见登记和页面缓存各一份
        #expect(await f.reader.calls == 1)
        let activation = try #require(scope.activation)
        let title = try await scope.snapshot(key: f.key, activation: activation, pipeline: pipeline, pixels: nil)
        #expect(title?.image?.image === node.image?.image)
        for row in rows.dropFirst() { row.cancel() }
        for row in rows.dropFirst() { await row.value }
        try await f.reader.replaceName()
        await pipeline.profiles.invalidate([f.key])
        try await waitForProfilePage { node.nickname == "Updated" && node.image != nil }
        await f.reader.deny()
        await pipeline.projectionsChanged(.subjects(users: [f.key.userID.rawValue], rooms: []))
        try await waitForProfilePage { node.nickname == nil && node.image == nil }
        rows[0].cancel()
        await rows[0].value
        running.cancel()
        await running.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("其他作者占满订阅额度时，离屏节点放弃失去跟踪的头像")
    func evictedAuthor() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let scope = AuthorPresentationPageScope(context: .list(UUID()))
        let running = Task { await scope.run(pipeline: pipeline) }
        defer { running.cancel() }
        try await waitForProfilePage { scope.activation != nil }
        let node = pipeline.users.node(for: f.key, scope: scope, pipeline: pipeline, pixels: 96)
        let row = Task { await node.observe(pixels: 96) }
        defer { row.cancel() }
        try await waitForProfilePage { node.image != nil }
        row.cancel()
        await row.value
        #expect(node.image != nil)
        let page = await pipeline.profiles.activateVisiblePage()
        // 等最后一个可见登记释放，仅剩页面缓存。
        for _ in 0..<100 where await pipeline.profiles.diagnostics().visibleRows > 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<AuthorPresentationInterests.maximumAuthors {
            _ = try await pipeline.profiles.retainVisibleInterest(
                for: .init(userID: .init(uuid: UUID()), context: .relationship), activation: page)
        }
        try await waitForProfilePage { node.image == nil }
        #expect(scope.cachedSnapshot(key: f.key, pixels: 96, pipeline: pipeline) == nil)
        await pipeline.profiles.deactivate(page)
        running.cancel()
        await running.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("本地改名只通知对应昵称的读取者")
    func independentAuthorFields() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        try await pipeline.prepareLocalDisplay()
        let scope = AuthorPresentationPageScope(context: .list(UUID()))
        let node = pipeline.users.node(for: f.key, scope: scope, pipeline: pipeline, pixels: nil)
        let other = ProfileViewLookupKey(userID: .init(uuid: UUID()), context: .relationship)
        let peer = pipeline.users.node(for: other, scope: scope, pipeline: pipeline, pixels: nil)
        let page = await pipeline.profiles.activate()
        _ = try await pipeline.profiles.presentation(for: f.key, activation: page)
        try await waitForProfilePage { node.nickname == "Original" }
        let name = OSAllocatedUnfairLock(initialState: false)
        let unrelated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = node.nickname } onChange: { name.withLock { $0 = true } }
        withObservationTracking { _ = node.image; _ = peer.nickname } onChange: { unrelated.withLock { $0 = true } }
        try await f.reader.replaceName()
        await pipeline.profiles.invalidate([f.key])
        let next = await pipeline.profiles.activate()
        _ = try await pipeline.profiles.presentation(for: f.key, activation: next)
        try await waitForProfilePage { node.nickname == "Updated" }
        #expect(name.withLock { $0 })
        #expect(!unrelated.withLock { $0 })
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("进入和重进聊天页首帧复用有效头像，撤权后不再复用", arguments: [false, true])
    func chatAvatarFirstFrame(direct: Bool) async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let f = try await ProfilePipelineFixture(direct: direct, directPeer: direct)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root])
        let pipeline = f.pipeline(thumbnails)
        try await pipeline.prepareLocalDisplay()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil }
        let probe = ChatAvatarProbe()
        window.rootViewController = UIHostingController(rootView:
            ChatAvatarHost(probe: probe, key: f.key, room: f.pageContext)
                .environment(\.avatarPipeline, pipeline)
                .environment(\.displayScale, 3))
        window.isHidden = false
        try await waitForProfilePage { probe.frames.withLock { $0[0]?.last == true } }
        try await Task.sleep(for: .milliseconds(50))
        probe.frames.withLock { $0[0] = [] }
        probe.phase = .background
        try await waitForProfilePage { probe.frames.withLock { $0[0]?.isEmpty == false } }
        #expect(probe.frames.withLock { $0[0]?.contains(false) == false })
        probe.frames.withLock { $0[0] = [] }
        probe.phase = .active
        try await waitForProfilePage { probe.frames.withLock { $0[0]?.last == true } }
        #expect(probe.frames.withLock { $0[0]?.first == true })
        for page in 1...3 {
            probe.page = page
            try await waitForProfilePage { probe.frames.withLock { $0[page] != nil } }
            #expect(probe.frames.withLock { $0[page]?.allSatisfy { $0 } == true })
        }
        #expect(await f.reader.calls == 1)
        await f.reader.deny()
        await pipeline.projectionsChanged()
        try await waitForProfilePage { probe.frames.withLock { $0[3]?.last == false } }
        probe.page = 4
        try await waitForProfilePage { probe.frames.withLock { $0[4] != nil } }
        #expect(probe.frames.withLock { $0[4]?.first == false })
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("可见私聊行在同一页面内响应头像添加、移除和授权拒绝")
    func visibleAvatarFollowsChanges() async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let f = try await ProfilePipelineFixture(directPeer: true, seedCache: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root])
        let pipeline = f.pipeline(thumbnails)
        try await pipeline.prepareLocalDisplay()
        try await f.reader.setAvatar(false, revision: 2)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let scope = AuthorPresentationPageScope(context: .list(UUID()))
        let running = Task { await scope.run(pipeline: pipeline) }
        defer { running.cancel() }
        let rendered = OSAllocatedUnfairLock(initialState: false)
        window.rootViewController = UIHostingController(rootView:
            ProfilePresentationView(key: f.key, size: 52) { profile in
                ProfileAvatar(user: profile, size: 52)
                    .onChange(of: profile.image != nil, initial: true) { _, visible in
                        rendered.withLock { $0 = visible }
                    }
            }
            .environment(\.avatarPipeline, pipeline)
            .environment(\.authorPresentationPageScope, scope)
            .environment(\.displayScale, 2)
            .environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        try await waitForProfilePage { pipeline.localDisplay?.value(for: f.key) != nil }
        let page = try #require(scope.activation)
        #expect(!rendered.withLock { $0 })
        try await f.reader.setAvatar(true, revision: 3)
        await pipeline.projectionsChanged(.subjects(users: [f.key.userID.rawValue], rooms: []))
        try await waitForProfilePage { rendered.withLock { $0 } }
        try await f.reader.setAvatar(false, revision: 4)
        await pipeline.projectionsChanged(.subjects(users: [f.key.userID.rawValue], rooms: []))
        try await waitForProfilePage {
            !rendered.withLock { $0 } && scope.cachedSnapshot(key: f.key, pixels: 104, pipeline: pipeline) != nil
        }
        try await f.reader.setAvatar(true, revision: 5)
        await pipeline.projectionsChanged(.subjects(users: [f.key.userID.rawValue], rooms: []))
        try await waitForProfilePage { rendered.withLock { $0 } }
        await f.reader.deny()
        await pipeline.projectionsChanged(.subjects(users: [f.key.userID.rawValue], rooms: []))
        try await waitForProfilePage { !rendered.withLock { $0 } && pipeline.localDisplay?.value(for: f.key) == nil }
        #expect(scope.activation == page)
        running.cancel()
        await running.value
        await pipeline.close()
        await thumbnails.close()
        try await f.files.close()
    }

    @Test("资料变化保留页面订阅，重新授权后显示头像，拒绝后清除旧像素")
    func projectionRefreshKeepsPage() async throws {
        let f = try await ProfilePipelineFixture(seedCache: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root])
        let pipeline = f.pipeline(thumbnails)
        let scope = AuthorPresentationPageScope(context: .list(UUID()))
        let running = Task { await scope.run(pipeline: pipeline) }
        defer { running.cancel() }
        try await waitForProfilePage { scope.activation != nil }
        let (page, interest) = try await scope.retain(f.key, pipeline: pipeline)
        let first = try await scope.snapshot(key: f.key, activation: page, pipeline: pipeline, pixels: 52)
        #expect(first?.image != nil)
        let original = scope.revision(for: f.key)
        await pipeline.projectionsChanged(.subjects(users: [], rooms: [UUID().uuidString]))
        #expect(scope.cachedSnapshot(key: f.key, pixels: 52, pipeline: pipeline)?.image != nil)
        try await f.reader.replaceName()
        await pipeline.projectionsChanged()
        try await waitForProfilePage { scope.revision(for: f.key) != original }
        #expect(scope.activation == page)
        #expect(scope.cachedSnapshot(key: f.key, pixels: 52, pipeline: pipeline) == nil)
        let updated = try await scope.snapshot(key: f.key, activation: page, pipeline: pipeline, pixels: 52)
        #expect(updated?.name == "Updated")
        #expect(updated?.image != nil)
        let revision = scope.revision(for: f.key)
        await f.reader.deny()
        await pipeline.projectionsChanged()
        try await waitForProfilePage { scope.revision(for: f.key) != revision }
        #expect(scope.cachedSnapshot(key: f.key, pixels: 52, pipeline: pipeline) == nil)
        #expect(try await pipeline.snapshot(key: f.key, activation: page, pixels: 52) == nil)
        await pipeline.profiles.releaseVisibleInterest(interest)
        running.cancel()
        await running.value
        await pipeline.close()
        await thumbnails.close()
        try await f.files.close()
    }

    @Test("cold avatar recovery keeps the name, refreshes missing or rejected capabilities and reuses warm bytes",
          arguments: ["missing", "metadata", "rejected", "notFound", "transport", "unsigned"])
    func coldAvatarRecovery(scenario: String) async throws {
        let initialError: (any Error)?
        switch scenario {
        case "rejected": initialError = ClientMediaTransferError.authorizationDenied
        case "notFound": initialError = HTTPFailure(kind: .httpStatus, service: "mediaProvider", statusCode: 404)
        default: initialError = nil
        }
        let f = try await ProfilePipelineFixture(seedCache: false, initialByteError: initialError)
        defer { try? FileManager.default.removeItem(at: f.root) }
        if !["rejected", "notFound"].contains(scenario) {
            await f.reader.withholdFirstDownloadPlan(failRefresh: scenario == "transport", omitAllPlans: scenario == "unsigned", omitFirstAvatar: scenario == "metadata")
        }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let page = await pipeline.profiles.activate()
        _ = try await pipeline.profiles.presentation(for: f.key, activation: page)
        let initialDeadline = try #require(await pipeline.profiles.authorizationDeadline(for: f.key, activation: page))
        let first = try #require(try await pipeline.snapshot(key: f.key, activation: page, pixels: 32))
        #expect(first.name == "Original" && first.deadline > .now)
        #expect(first.deadline <= (await pipeline.profiles.authorizationDeadline(for: f.key, activation: page) ?? initialDeadline))
        #expect(await f.reader.calls == 2)
        if ["transport", "unsigned"].contains(scenario) {
            #expect(first.image == nil && first.avatarRetryAt != nil)
            let immediate = try #require(try await pipeline.snapshot(key: f.key, activation: page, pixels: 32))
            #expect(immediate.name == "Original" && immediate.image == nil)
            #expect(await f.reader.calls == 2)
            await f.reader.allowRefresh()
            try await Task.sleep(for: .seconds(2.6))
        } else { #expect(first.image != nil && first.avatarRetryAt == nil) }
        let restored = try #require(try await pipeline.snapshot(key: f.key, activation: page, pixels: 32))
        #expect(restored.image != nil && restored.name == "Original" && restored.avatarRetryAt == nil)
        #expect(await f.reader.calls == (["transport", "unsigned"].contains(scenario) ? 3 : 2))
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("a renewed download grant can finish after the original metadata lease expires")
    func renewedPixelsSurviveOriginalMetadataExpiry() async throws {
        let f = try await ProfilePipelineFixture(seedCache: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        await f.reader.withholdFirstDownloadPlan(failRefresh: false)
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        await f.reader.shortenFirstLease(to: 1, beforeRefresh: { clock.withLock { $0 += .seconds(2) } })
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root])
        let pipeline = f.pipeline(thumbnails, now: { clock.withLock { $0 } }, sleepUntil: { _ in try Task.checkCancellation() })
        let page = await pipeline.profiles.activate()
        _ = try await pipeline.profiles.presentation(for: f.key, activation: page)
        let original = try #require(await pipeline.profiles.authorizationDeadline(for: f.key, activation: page))
        let snapshot = try #require(try await pipeline.snapshot(key: f.key, activation: page, pixels: 32))
        let now = clock.withLock { $0 }
        #expect(original <= now && snapshot.deadline > now)
        #expect(snapshot.image != nil && snapshot.name == "Original" && snapshot.avatarRetryAt == nil)
        #expect(snapshot.deadline <= (await pipeline.profiles.avatarReadGrant(for: f.key, activation: page)?.deadline ?? original))
        #expect(await f.reader.calls == 2)
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("old decoded pixels cannot borrow a new lease, while the renewed name remains displayable")
    func oldDecodeDoesNotBorrowRenewal() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        await f.reader.shortenFirstLease(to: 1)
        await f.reader.removeDownloadPlan()
        let entered = AsyncStream<Void>.makeStream(), gate = ProfileDecodeGate()
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]) { _, _ in
            await gate.wait(entered.continuation)
            return SendableImage(image: UIImage())
        }
        let pipeline = f.pipeline(thumbnails, now: { clock.withLock { $0 } }, sleepUntil: { _ in try Task.checkCancellation() })
        let page = await pipeline.profiles.activate()
        let pending = Task {
            defer { entered.continuation.finish() }
            return try await pipeline.snapshot(key: f.key, activation: page, pixels: 32)
        }
        var starts = entered.stream.makeAsyncIterator()
        guard await starts.next() != nil else {
            let result = await pending.result
            Issue.record("The decode did not start: \(String(describing: result)); reads=\(await f.reader.calls); grant=\(String(describing: await pipeline.profiles.avatarReadGrant(for: f.key, activation: page)?.deadline))")
            await pipeline.close(); await thumbnails.close(); try await f.files.close()
            return
        }
        let original = try #require(await pipeline.profiles.avatarReadGrant(for: f.key, activation: page))
        let renewed = try #require(try await pipeline.profiles.refreshAvatarReadGrant(for: f.key, activation: page, replacing: original.avatar))
        clock.withLock { $0 = original.deadline + .milliseconds(1) }
        await gate.release()
        let snapshot = try #require(try await pending.value)
        #expect(snapshot.name == "Original" && snapshot.deadline > clock.withLock { $0 })
        #expect(snapshot.image == nil && snapshot.avatarRetryAt != nil)
        #expect(snapshot.deadline <= renewed.deadline)
        await pipeline.close(); await thumbnails.close(); try await f.files.close(); entered.continuation.finish()
    }

    @Test("authorized metadata without a download URL renders an already cached avatar")
    func cachedAvatarWithoutDownloadPlan() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await f.reader.removeDownloadPlan()
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let activation = await pipeline.profiles.activate()
        let snapshot = try #require(try await pipeline.snapshot(key: f.key, activation: activation, pixels: 64))
        #expect(snapshot.image != nil && snapshot.name == "Original")
        #expect(await pipeline.profiles.avatarReadGrant(for: f.key, activation: activation)?.avatar.plan == nil)
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("opening own profile does not revoke the account page's unchanged avatar grant")
    func openingProfileRetainsAccountAvatarGrant() async throws {
        let f = try await ProfilePipelineFixture(relationship: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let activation = await pipeline.profiles.activate()
        _ = try await pipeline.snapshot(key: f.key, activation: activation, pixels: 64)
        let before = try #require(await pipeline.profiles.cachedSnapshot(for: f.key, activation: activation))
        let profile = await f.reader.value.view
        let service = try ProfileIntentServiceFixture(confirmedProfile: profile)
        let store = PublicIdentitySettingsStore(service: service, attachmentStager: nil)
        await store.load()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let appeared = AsyncStream<Void>.makeStream()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            PublicIdentitySettingsView(store: store).onAppear { appeared.continuation.yield(()) }
        }.environment(\.avatarPipeline, pipeline))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil; store.stopObserving() }
        var iterator = appeared.stream.makeAsyncIterator(); _ = await iterator.next()
        try await Task.sleep(for: .milliseconds(200))
        let after = try #require(await pipeline.profiles.cachedSnapshot(for: f.key, activation: activation))
        #expect(after.deadline == before.deadline)
        #expect(after.presentation.view == before.presentation.view)
        #expect(after.avatar?.mediaID == before.avatar?.mediaID)
        appeared.continuation.finish()
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("local display reaches the first UI identity callback during offline page reentry")
    func localFirstPaintAndReentry() async throws {
        let f = try await ProfilePipelineFixture(direct: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        try await pipeline.prepareLocalDisplay()
        let page = await pipeline.profiles.activate()
        _ = try await pipeline.snapshot(key: f.key, activation: page, pixels: nil)
        try await waitForProfilePage { pipeline.localDisplay?.value(for: f.key)?.name == "Original" }
        await pipeline.profiles.deactivate(page)
        await pipeline.profiles.invalidate([f.key])
        await f.reader.setOffline()
        let probe = LocalProfileFirstPaintProbe()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: LocalProfileFirstPaintHost(probe: probe, key: f.key)
            .environment(\.avatarPipeline, pipeline))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForProfilePage { !probe.identities.isEmpty }
        #expect((probe.identities.first ?? nil) == "Original")
        probe.visible = false
        try await Task.sleep(for: .milliseconds(50))
        probe.visible = true
        try await waitForProfilePage { probe.identities.count >= 2 }
        #expect(probe.identities.allSatisfy { $0 == "Original" })
        await pipeline.projectionsChanged()
        #expect(pipeline.localDisplay?.value(for: f.key)?.name == "Original")
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("renaming updates live identity without an intermediate nil callback")
    func localRenameReplacesContentWithoutBlanking() async throws {
        let f = try await ProfilePipelineFixture(direct: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        try await pipeline.prepareLocalDisplay()
        let page = await pipeline.profiles.activate()
        _ = try await pipeline.snapshot(key: f.key, activation: page, pixels: nil)
        try await waitForProfilePage { pipeline.localDisplay?.value(for: f.key)?.name == "Original" }
        let probe = LocalProfileFirstPaintProbe()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: LocalProfileFirstPaintHost(probe: probe, key: f.key)
            .environment(\.avatarPipeline, pipeline))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForProfilePage { !probe.identities.isEmpty }
        try await f.reader.replaceName()
        await pipeline.profiles.invalidate([f.key])
        let next = await pipeline.profiles.activate()
        _ = try await pipeline.profiles.presentation(for: f.key, activation: next)
        try await waitForProfilePage { (probe.identities.last ?? nil) == "Updated" }
        #expect((probe.identities.first ?? nil) == "Original")
        #expect(probe.identities.allSatisfy { $0 != nil })
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("names publish before a suspended avatar decode, then explicit denial removes them")
    func localNamesDoNotWaitForAvatarPixels() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let entered = AsyncStream<Void>.makeStream(), gate = ProfileDecodeGate()
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]) { _, _ in
            await gate.wait(entered.continuation); return SendableImage(image: UIImage())
        }
        let pipeline = f.pipeline(thumbnails)
        try await pipeline.prepareLocalDisplay()
        let page = await pipeline.profiles.activate()
        let image = Task { try await pipeline.snapshot(key: f.key, activation: page, pixels: 16) }
        var iterator = entered.stream.makeAsyncIterator(); _ = await iterator.next()
        #expect(pipeline.localDisplay?.value(for: f.key)?.name == "Original")
        await gate.release(); _ = try await image.value
        await pipeline.profiles.invalidate([f.key])
        #expect(pipeline.localDisplay?.value(for: f.key)?.name == "Original")
        await f.reader.deny()
        let next = await pipeline.profiles.activate()
        _ = try await pipeline.profiles.presentation(for: f.key, activation: next)
        try await waitForProfilePage { pipeline.localDisplay?.value(for: f.key) == nil }
        await pipeline.close(); await thumbnails.close(); try await f.files.close(); entered.continuation.finish()
    }

    @Test("nested list pages preserve the original grant deadline across a short background transition")
    func nestedListReentry() async throws {
        let f = try await ProfilePipelineFixture(direct: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let probe = ProfileListLifecycleProbe()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            ProfileListLifecycleHost(probe: probe, key: f.key, pipeline: pipeline)
                .environment(\.avatarPipeline, pipeline))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForProfilePage { probe.loadedPages.contains(0) }
        let original = try #require(probe.scopes[0])
        probe.page = 1
        try await waitForProfilePage { probe.loadedPages.contains(1) }
        #expect(probe.scopes[1] === original)
        #expect(probe.initialNames[1] == "Original")
        #expect(await f.reader.calls == 1)
        probe.page = 2
        try await waitForProfilePage { probe.loadedPages.contains(2) }
        #expect(probe.scopes[2] === original)
        #expect(probe.initialNames[2] == "Original")
        let activation = original.activation
        let deadline = try #require(original.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline)?.deadline)
        try await waitForProfilePage { probe.displayedIdentityName == "Original" }
        try await Task.sleep(for: .milliseconds(50))
        probe.phase = .inactive
        try await waitForProfilePage { probe.observedPhase == .inactive }
        #expect(probe.displayedIdentityName == "Original")
        #expect(original.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline)?.deadline == deadline)
        try await Task.sleep(for: .milliseconds(50))
        probe.phase = .background
        try await waitForProfilePage { probe.observedPhase == .background && probe.displayedIdentityName == nil }
        #expect(original.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline)?.deadline == deadline)
        #expect(await f.reader.calls == 1)
        try await Task.sleep(for: .milliseconds(50))
        probe.phase = .active
        try await waitForProfilePage {
            probe.observedPhase == .active && probe.displayedIdentityName == "Original" &&
            original.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline)?.name == "Original"
        }
        #expect(probe.displayedIdentityName == "Original")
        #expect(original.activation == activation)
        #expect(original.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline)?.name == "Original")
        #expect(await f.reader.calls == 1)
        // Sharing must not turn a revoked value into a stale-while-revalidate name.
        try await Task.sleep(for: .milliseconds(50))
        await pipeline.profiles.invalidate([f.key])
        try await waitForProfilePage { original.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline) == nil }
        await pipeline.projectionsChanged()
        #expect(original.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline) == nil)
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }
    @Test("a retained offscreen page snapshot yields the account subscription budget to a newly visible page")
    func offscreenSnapshotYieldsSubscriptionBudget() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let scope = AuthorPresentationPageScope(context: f.pageContext)
        let running = Task { await scope.run(pipeline: pipeline) }
        try await waitForProfilePage { scope.activation != nil }
        let row = try await scope.retain(f.key, pipeline: pipeline)
        #expect(try await scope.snapshot(key: f.key, activation: row.0, pipeline: pipeline, pixels: nil)?.name == "Original")
        await pipeline.profiles.releaseVisibleInterest(row.1)
        #expect(try await pipeline.profiles.visibleProfileKeys(for: [row.0]) == [f.key])
        let other = await pipeline.profiles.activateVisiblePage()
        for _ in 0..<128 {
            let key = ProfileViewLookupKey(userID: .init(uuid: UUID()), context: .relationship)
            _ = try await pipeline.profiles.retainVisibleInterest(for: key, activation: other)
        }
        #expect(try await pipeline.profiles.visibleProfileKeys(for: [row.0]).isEmpty)
        #expect(try await pipeline.profiles.visibleProfileKeys(for: [other]).count == 128)
        await pipeline.profiles.deactivate(other)
        running.cancel(); await running.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("recipient authorized alias takes precedence over nickname and clears to nickname")
    func aliasDisplay() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        try await f.reader.replaceNickname("Room name")
        try await f.reader.replaceAlias("My private name")
        let first = await pipeline.profiles.activate()
        #expect(try await pipeline.snapshot(key: f.key, activation: first, pixels: nil)?.name == "My private name")
        await pipeline.profiles.deactivate(first)
        try await f.reader.replaceAlias(nil)
        let second = await pipeline.profiles.activate()
        #expect(try await pipeline.snapshot(key: f.key, activation: second, pixels: nil)?.name == "Room name")
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("an alias replacement during image decode withdraws the old combined result")
    func aliasReplacementDuringDecode() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let starts = AsyncStream<Void>.makeStream(), gate = ProfileDecodeGate()
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]) { _, _ in await gate.wait(starts.continuation); return SendableImage(image: UIImage()) }
        let pipeline = f.pipeline(thumbnails), first = await pipeline.profiles.activate()
        let decode = Task { try await pipeline.snapshot(key: f.key, activation: first, pixels: 16) }
        var entered = starts.stream.makeAsyncIterator(); _ = await entered.next()
        try await f.reader.replaceAlias("New alias")
        let second = await pipeline.profiles.activate()
        _ = try await pipeline.profiles.presentation(for: f.key, activation: second)
        await gate.release()
        #expect(try await decode.value == nil)
        await pipeline.close(); await thumbnails.close(); try await f.files.close(); starts.continuation.finish()
    }

    @Test("name-only selector rows share authorization, skip byte work and reauthorize after reentry")
    func nameOnlySelector() async throws {
        let f = try await ProfilePipelineFixture(direct: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        // Any accidental download now fails through NoProfileByteIO.
        try FileManager.default.removeItem(at: f.cachedFile)
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]) { _, _ in
            Issue.record("A name-only label must not decode an image")
            return nil
        }
        let pipeline = f.pipeline(thumbnails), scope = AuthorPresentationPageScope(context: .list(UUID()))
        let running = Task { await scope.run(pipeline: pipeline) }
        try await waitForProfilePage { scope.activation != nil }
        let a = try await scope.retain(f.key, pipeline: pipeline), b = try await scope.retain(f.key, pipeline: pipeline)
        let first = Task { try await scope.snapshot(key: f.key, activation: a.0, pipeline: pipeline, pixels: nil) }
        let second = Task { try await scope.snapshot(key: f.key, activation: b.0, pipeline: pipeline, pixels: nil) }
        let x = try #require(await first.value), y = try #require(await second.value)
        #expect(x.key == f.key && y.key == f.key)
        #expect(x.name == "Original" && y.name == "Original" && x.image == nil && y.image == nil)
        #expect(await f.reader.calls == 1)
        // A reconstructed row can render immediately without publishing a fake name.
        #expect(scope.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline)?.name == "Original")
        #expect(scope.cachedSnapshot(key: f.key, pixels: 64, pipeline: pipeline) == nil)
        // Tab rows disappear, but the parent page retains bounded cache interests.
        for row in [a, b] { await pipeline.profiles.releaseVisibleInterest(row.1) }
        #expect(scope.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline)?.name == "Original")
        let returningRow = try await scope.retain(f.key, pipeline: pipeline)
        #expect(scope.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline)?.name == "Original")
        await pipeline.profiles.releaseVisibleInterest(returningRow.1)
        // Hidden-tab changes must still revoke the cached presentation.
        await pipeline.profiles.invalidate([f.key])
        try await waitForProfilePage { scope.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline) == nil }
        scope.hide()
        #expect(scope.cachedSnapshot(key: f.key, pixels: nil, pipeline: pipeline) == nil)
        running.cancel(); await running.value
        await f.reader.deny()
        let reentered = Task { await scope.run(pipeline: pipeline) }
        try await waitForProfilePage { scope.activation != nil }
        let c = try await scope.retain(f.key, pipeline: pipeline)
        #expect(try await scope.snapshot(key: f.key, activation: c.0, pipeline: pipeline, pixels: nil) == nil)
        #expect(await f.reader.calls == 2)
        await pipeline.profiles.releaseVisibleInterest(c.1)
        scope.hide(); reentered.cancel(); await reentered.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("a verified cached PNG still requires fresh page authorization")
    func cachedBytesNeedFreshAccess() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let first = await pipeline.profiles.activate()
        let value = try #require(await pipeline.snapshot(key: f.key, activation: first, pixels: 16))
        #expect(value.name == "Original" && value.image?.image.cgImage?.width == 16)
        await pipeline.profiles.deactivate(first)
        await f.reader.deny()
        let second = await pipeline.profiles.activate()
        #expect(try await pipeline.snapshot(key: f.key, activation: second, pixels: 16) == nil)
        #expect(FileManager.default.fileExists(atPath: f.cachedFile.path))
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("a delayed image decode cannot cross profile invalidation, projection change or close", arguments: ["invalidate", "projection", "close"])
    func lateDecode(boundary: String) async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let starts = AsyncStream<Void>.makeStream(), gate = ProfileDecodeGate()
        let image = SendableImage(image: UIImage())
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]) { _, _ in
            await gate.wait(starts.continuation); return image
        }
        let pipeline = f.pipeline(thumbnails), activation = await pipeline.profiles.activate()
        let task = Task { try await pipeline.snapshot(key: f.key, activation: activation, pixels: 16) }
        var entered = starts.stream.makeAsyncIterator(); _ = await entered.next()
        switch boundary {
        case "invalidate": await pipeline.profiles.invalidate([f.key])
        case "projection": await pipeline.projectionsChanged()
        default: await pipeline.close()
        }
        await gate.release()
        #expect(try await task.value == nil)
        await pipeline.close(); await thumbnails.close(); try await f.files.close(); starts.continuation.finish()
    }

    @Test("newer profile or nickname data during decoding cannot be combined with the old name and image", arguments: [false, true])
    func replacementDuringDecode(nicknameOnly: Bool) async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let starts = AsyncStream<Void>.makeStream(), gate = ProfileDecodeGate()
        let image = SendableImage(image: UIImage())
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]) { _, _ in
            await gate.wait(starts.continuation); return image
        }
        let pipeline = f.pipeline(thumbnails), first = await pipeline.profiles.activate()
        let task = Task { try await pipeline.snapshot(key: f.key, activation: first, pixels: 16) }
        var entered = starts.stream.makeAsyncIterator(); _ = await entered.next()
        if nicknameOnly { try await f.reader.replaceNickname("Room name") }
        else { try await f.reader.replaceName() }
        let second = await pipeline.profiles.activate()
        let replacement = try await pipeline.profiles.presentation(for: f.key, activation: second)
        if nicknameOnly { #expect(replacement?.groupMember?.groupNickname == "Room name") }
        else { #expect(replacement?.view.publicIdentity?.displayName == "Updated") }
        await gate.release()
        #expect(try await task.value == nil)
        await pipeline.close(); await thumbnails.close(); try await f.files.close(); starts.continuation.finish()
    }

    @Test("authorized group nickname takes precedence and clearing it restores the public name")
    func nicknameDisplay() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        try await f.reader.replaceNickname("Room name")
        let first = await pipeline.profiles.activate()
        #expect(try await pipeline.snapshot(key: f.key, activation: first, pixels: 16)?.name == "Room name")
        try await f.reader.replaceNickname(nil)
        let second = await pipeline.profiles.activate()
        #expect(try await pipeline.snapshot(key: f.key, activation: second, pixels: 16)?.name == "Original")
        #expect(await pipeline.profiles.cachedPresentation(for: f.key, activation: second)?.groupMember?.revision.rawValue == 2)
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("visible group and direct rows share page authority and page reentry reauthorizes cached pixels", arguments: [false, true])
    func sharedVisiblePage(direct: Bool) async throws {
        let f = try await ProfilePipelineFixture(direct: direct)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let scope = AuthorPresentationPageScope(context: f.pageContext)
        #expect(f.pageContext.authorRoomID == f.key.context.authorizationRoomID)
        let running = Task { await scope.run(pipeline: pipeline) }
        try await waitForProfilePage { scope.activation != nil }
        let a = try await scope.retain(f.key, pipeline: pipeline), b = try await scope.retain(f.key, pipeline: pipeline)
        #expect(a.0 == b.0)
        let first = Task { try await scope.snapshot(key: f.key, activation: a.0, pipeline: pipeline, pixels: 16) }
        let second = Task { try await scope.snapshot(key: f.key, activation: b.0, pipeline: pipeline, pixels: 16) }
        #expect(try await first.value?.image != nil)
        #expect(try await second.value?.image != nil)
        #expect(await f.reader.calls == 1)
        await pipeline.profiles.releaseVisibleInterest(a.1)
        #expect(await pipeline.profiles.cachedPresentation(for: f.key, activation: b.0) != nil)
        await pipeline.profiles.releaseVisibleInterest(b.1)
        scope.hide(); running.cancel(); await running.value
        #expect(await pipeline.profiles.diagnostics().activations == 0)
        await f.reader.deny()
        let resumed = Task { await scope.run(pipeline: pipeline) }
        try await waitForProfilePage { scope.activation != nil }
        let c = try await scope.retain(f.key, pipeline: pipeline)
        #expect(c.0 != a.0)
        #expect(try await scope.snapshot(key: f.key, activation: c.0, pipeline: pipeline, pixels: 16) == nil)
        #expect(await f.reader.calls == 2)
        await pipeline.profiles.releaseVisibleInterest(c.1)
        scope.hide(); resumed.cancel(); await resumed.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("group and direct page hiding reject late decode while a row still holds interest", arguments: [false, true])
    func pageHideFencesDecode(direct: Bool) async throws {
        let f = try await ProfilePipelineFixture(direct: direct)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let starts = AsyncStream<Void>.makeStream(), gate = ProfileDecodeGate()
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]) { _, _ in
            await gate.wait(starts.continuation); return SendableImage(image: UIImage())
        }
        let pipeline = f.pipeline(thumbnails)
        let scope = AuthorPresentationPageScope(context: f.pageContext), running = Task { await scope.run(pipeline: pipeline) }
        try await waitForProfilePage { scope.activation != nil }
        let row = try await scope.retain(f.key, pipeline: pipeline)
        let decode = Task { try await scope.snapshot(key: f.key, activation: row.0, pipeline: pipeline, pixels: 16) }
        var entered = starts.stream.makeAsyncIterator(); _ = await entered.next()
        scope.hide()
        await gate.release()
        #expect(try await decode.value == nil)
        await pipeline.profiles.releaseVisibleInterest(row.1)
        running.cancel(); await running.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close(); starts.continuation.finish()
    }

    @Test("the page observes a complete key revision snapshot without refreshing unaffected rows")
    func pageKeyInvalidations() async throws {
        let f = try await ProfilePipelineFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let scope = AuthorPresentationPageScope(context: f.pageContext), running = Task { await scope.run(pipeline: pipeline) }
        try await waitForProfilePage { scope.activation != nil }
        let other = ProfileViewLookupKey(userID: .init(uuid: UUID()), context: f.key.context)
        let stable = ProfileViewLookupKey(userID: .init(uuid: UUID()), context: f.key.context)
        let a = try await scope.retain(f.key, pipeline: pipeline), b = try await scope.retain(other, pipeline: pipeline)
        let c = try await scope.retain(stable, pipeline: pipeline)
        await pipeline.profiles.invalidate([f.key]); await pipeline.profiles.invalidate([other])
        try await waitForProfilePage { scope.revision(for: f.key) != nil && scope.revision(for: other) != nil }
        #expect(scope.revision(for: stable) == nil)
        for row in [a, b, c] { await pipeline.profiles.releaseVisibleInterest(row.1) }
        scope.hide(); running.cancel(); await running.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }

    @Test("a direct page rejects another peer and wrong lookup contexts before issuing requests")
    func directPageContextIsolation() async throws {
        let f = try await ProfilePipelineFixture(direct: true)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thumbnails = LocalMediaThumbnailCache(directories: [f.root]), pipeline = f.pipeline(thumbnails)
        let scope = AuthorPresentationPageScope(context: f.pageContext)
        let running = Task { await scope.run(pipeline: pipeline) }
        try await waitForProfilePage { scope.activation != nil }
        let activation = try #require(scope.activation)
        let wrongKeys: [ProfileViewLookupKey] = [
            .init(userID: .init(uuid: UUID()), context: .directConversation),
            .init(userID: .init(uuid: UUID()), context: f.key.context),
            .init(userID: f.key.userID, context: .directConversation),
            .init(userID: f.key.userID, context: .relationship),
            .init(userID: f.key.userID, context: .room(.init(uuid: UUID()))),
            .init(userID: f.actor, context: .directConversation),
            .init(userID: f.actor, context: .relationship)
        ]
        for key in wrongKeys {
            await #expect(throws: ProfilePresentationError.inactive) { try await scope.retain(key, pipeline: pipeline) }
            await #expect(throws: ProfilePresentationError.inactive) {
                try await scope.snapshot(key: key, activation: activation, pipeline: pipeline, pixels: 16)
            }
        }
        #expect(await f.reader.calls == 0)
        let ownKey = ProfileViewLookupKey(userID: f.actor, context: f.key.context)
        let own = try await scope.retain(ownKey, pipeline: pipeline)
        let peer = try await scope.retain(f.key, pipeline: pipeline)
        #expect(own.0 == peer.0)
        #expect(try await scope.snapshot(key: f.key, activation: peer.0, pipeline: pipeline, pixels: 16)?.name == "Original")
        await pipeline.profiles.invalidate([f.key])
        try await waitForProfilePage { scope.revision(for: f.key) != nil }
        #expect(scope.revision(for: ownKey) == nil)
        for row in [own, peer] { await pipeline.profiles.releaseVisibleInterest(row.1) }
        scope.hide(); running.cancel(); await running.value
        await pipeline.close(); await thumbnails.close(); try await f.files.close()
    }
}

@MainActor
@Observable
private final class ChatAvatarProbe {
    var page = 0
    var phase = ScenePhase.active
    let rootID = UUID()
    let frames = OSAllocatedUnfairLock(initialState: [Int: [Bool]]())
}

private struct ChatAvatarHost: View {
    let probe: ChatAvatarProbe
    let key: ProfileViewLookupKey
    let room: AuthorPresentationPageScope.Context

    var body: some View {
        let page = probe.page
        let inChat = !page.isMultiple(of: 2)
        let size: CGFloat = inChat ? 32 : 52
        ProfilePresentationView(key: key, size: size) { value in
            let hasImage = value.image != nil
            let _ = probe.frames.withLock { $0[page, default: []].append(hasImage) }
            ProfileAvatar(user: value, size: size)
        }
        .authorPresentationPage(context: inChat ? room : nil)
        .id(page)
        .authorPresentationPage(context: .list(probe.rootID))
        .environment(\.scenePhase, probe.phase)
    }
}

@MainActor
@Observable
private final class ProfileListLifecycleProbe {
    var page = 0
    var phase = ScenePhase.active
    var observedPhase = ScenePhase.active
    var displayedIdentityName: String?
    let rootID = UUID()
    var scopes: [Int: AuthorPresentationPageScope] = [:]
    var initialNames: [Int: String] = [:]
    var loadedPages: Set<Int> = []
}

private struct ProfileListLifecycleHost: View {
    let probe: ProfileListLifecycleProbe
    let key: ProfileViewLookupKey
    let pipeline: AvatarPipeline
    var body: some View {
        ProfileListLifecycleChild(probe: probe, key: key, pipeline: pipeline, page: probe.page)
            .authorPresentationPage(context: .list(UUID()))
            .id(probe.page)
            .authorPresentationPage(context: .list(probe.rootID))
            .environment(\.scenePhase, probe.phase)
    }
}

private struct ProfileListLifecycleChild: View {
    let probe: ProfileListLifecycleProbe
    let key: ProfileViewLookupKey
    let pipeline: AvatarPipeline
    let page: Int
    @Environment(\.authorPresentationPageScope) private var scope
    @Environment(\.scenePhase) private var phase
    var body: some View {
        VStack {
            Text("Profile lifecycle probe")
            AuthorizedProfileNameView(key: key)
            AuthorizedPublicHandleView(key: key) { identity in
                guard probe.page == page else { return }
                probe.displayedIdentityName = identity?.displayName
            }
        }
            .onChange(of: phase, initial: true) { _, value in probe.observedPhase = value }
            .onAppear {
                if let name = scope?.cachedSnapshot(key: key, pixels: nil, pipeline: pipeline)?.name {
                    probe.initialNames[page] = name
                }
            }
            .task(id: scope?.activation) {
                guard let scope, scope.activation != nil,
                      let retained = try? await scope.retain(key, pipeline: pipeline) else { return }
                defer { Task { await pipeline.profiles.releaseVisibleInterest(retained.1) } }
                guard let value = try? await scope.snapshot(key: key, activation: retained.0, pipeline: pipeline, pixels: nil),
                      value.name == "Original", !Task.isCancelled else { return }
                probe.scopes[page] = scope
                probe.loadedPages.insert(page)
            }
    }
}

@MainActor
private func waitForProfilePage(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !predicate() { guard .now < deadline else { throw CancellationError() }; try await Task.sleep(for: .milliseconds(1)) }
}

@MainActor
private struct ProfilePipelineFixture {
    let root: URL, cachedFile: URL, key: ProfileViewLookupKey
    let pageContext: AuthorPresentationPageScope.Context
    let actor = UserID(uuid: UUID()), device = DeviceID(uuid: UUID())
    let reader: ProfilePipelineReader, files: ResourceMediaTestOwner
    init(direct: Bool = false, relationship: Bool = false, directPeer: Bool = false, seedCache: Bool = true, initialByteError: (any Error)? = nil) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-pipeline-\(UUID())")
        let png = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).pngData { context in
            UIColor.blue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let media = MediaID(uuid: UUID()), variant = ResourceVariantID(uuid: UUID())
        let checksum = try ResourceChecksum(value: SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined())
        let room = RoomID(uuid: UUID())
        key = .init(userID: .init(uuid: UUID()), context: directPeer ? .directConversation : relationship ? .relationship : .room(room))
        pageContext = direct ? .direct(roomID: room, actorUserID: actor, peerUserID: key.userID) : .group(room)
        let now = Date(), rev = try #require(ProfileRevision(rawValue: 1))
        let view = try ProfileView(userID: key.userID,
            publicIdentity: .init(userID: key.userID, handle: .init("profile"), displayName: "Original", accountKind: .regular),
            avatar: .init(mediaID: media), state: .active, revision: rev, visibilityRevision: rev)
        let lease = try PresentationAccessLease(actorUserID: actor, deviceID: device, key: key,
            profileRevision: rev, visibilityRevision: rev, contextRevision: 1, observedAt: now, validUntil: now.addingTimeInterval(300))
        let avatar = try ResourceAvatarAccess(mediaID: media, variantID: variant, version: 1, checksum: checksum,
            plan: .init(mode: .httpGet, url: #require(URL(string: "https://delivery.invalid/avatar")),
                expiresAt: now.addingTimeInterval(120), expectedByteCount: Int64(png.count), checksum: checksum))
        reader = .init(value: try .init(view: view, lease: lease), avatar: avatar)
        files = try await makeResourceMediaTestDownloader(downloader: .init(targetResolver: NoProfileByteIO(),
            byteTransfer: ProfilePipelineBytes(png, initialError: initialByteError)), directory: root)
        if seedCache {
            let seeded = try await files.avatar(avatar, home: .account(key.userID))
            cachedFile = seeded.fileURL
            await seeded.release()
        } else { cachedFile = root.appendingPathComponent("not-seeded") }
    }
    func pipeline(_ thumbnails: LocalMediaThumbnailCache,
                  now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                  sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { try await ContinuousClock().sleep(until: $0) }) -> AvatarPipeline {
        .init(profiles: .init(actorUserID: actor, deviceID: device, reader: reader, now: now, sleepUntil: sleepUntil),
            groups: .init(actorUserID: actor, deviceID: device, reader: NoProfileByteIO(), minimumRevision: { _ in 0 }),
            files: files.downloader, thumbnails: thumbnails, now: now)
    }
}
private actor ProfilePipelineReader: ProfilePresentationReading {
    var value: AuthorizedProfilePresentation
    var avatar: ResourceAvatarAccess
    func removeDownloadPlan() { avatar = avatar.withoutDownloadPlan() }
    var denied = false
    var offline = false
    private var omitFirstPlan = false, omitAllPlans = false, omitFirstAvatar = false, failRefresh = false
    func withholdFirstDownloadPlan(failRefresh: Bool, omitAllPlans: Bool = false, omitFirstAvatar: Bool = false) {
        omitFirstPlan = true; self.failRefresh = failRefresh; self.omitAllPlans = omitAllPlans; self.omitFirstAvatar = omitFirstAvatar
    }
    func allowRefresh() { failRefresh = false; omitAllPlans = false }
    func setOffline() { offline = true }
    func rejectOnline() { offline = false; denied = true }
    private var firstLifetime: TimeInterval?
    private var beforeRefresh: @Sendable () -> Void = {}
    func shortenFirstLease(to seconds: TimeInterval, beforeRefresh: @escaping @Sendable () -> Void = {}) {
        firstLifetime = seconds; self.beforeRefresh = beforeRefresh
    }
    var calls = 0
    init(value: AuthorizedProfilePresentation, avatar: ResourceAvatarAccess) { self.value = value; self.avatar = avatar }
    func deny() { denied = true }
    func replaceAlias(_ name: String?) throws {
        let alias = try ContactAlias(ownerUserID: value.lease.actorUserID, targetUserID: value.view.userID,
            remarkName: name, revision: #require(.init(rawValue: (value.contactAlias?.revision.rawValue ?? 0) + 1)))
        value = try .init(view: value.view, lease: value.lease, groupMember: value.groupMember, contactAlias: alias)
    }
    func replaceNickname(_ name: String?) throws {
        guard case .room(let room) = value.lease.key.context else { throw CancellationError() }
        let member = try GroupMemberPresentation(roomID: room, userID: value.view.userID,
            groupNickname: name, revision: #require(.init(rawValue: (value.groupMember?.revision.rawValue ?? 0) + 1)))
        value = try .init(view: value.view, lease: value.lease, groupMember: member, contactAlias: value.contactAlias)
    }
    func setAvatar(_ enabled: Bool, revision: UInt64) throws {
        let rev = try #require(ProfileRevision(rawValue: revision))
        let view = try ProfileView(userID: value.view.userID, publicIdentity: value.view.publicIdentity,
            avatar: enabled ? .init(mediaID: avatar.mediaID) : nil, state: .active,
            revision: rev, visibilityRevision: rev)
        let lease = try PresentationAccessLease(actorUserID: value.lease.actorUserID, deviceID: value.lease.deviceID,
            key: value.lease.key, profileRevision: rev, visibilityRevision: rev, contextRevision: 1,
            observedAt: Date(), validUntil: Date().addingTimeInterval(299))
        value = try .init(view: view, lease: lease)
    }
    func replaceName() throws {
        let rev = try #require(ProfileRevision(rawValue: 2)), previous = value
        let view = try ProfileView(userID: previous.view.userID,
            publicIdentity: .init(userID: previous.view.userID, handle: .init("profile"), displayName: "Updated", accountKind: .regular),
            avatar: previous.view.avatar, state: .active, revision: rev, visibilityRevision: rev)
        let lease = try PresentationAccessLease(actorUserID: previous.lease.actorUserID, deviceID: previous.lease.deviceID,
            key: previous.lease.key, profileRevision: rev, visibilityRevision: rev, contextRevision: 2,
            observedAt: Date(), validUntil: Date().addingTimeInterval(299))
        value = try .init(view: view, lease: lease, groupMember: previous.groupMember, contactAlias: previous.contactAlias)
    }
    func readPresentations(_ keys: [ProfileViewLookupKey]) async throws -> ProfilePresentationBatch {
        calls += 1
        if calls > 1 { beforeRefresh() }
        if offline { throw URLError(.notConnectedToInternet) }
        if calls > 1 && failRefresh { throw URLError(.cannotConnectToHost) }
        let key = value.lease.key
        var response = value
        if let firstLifetime {
            let lease = value.lease, now = Date()
            response = try .init(view: value.view, lease: .init(actorUserID: lease.actorUserID, deviceID: lease.deviceID,
                key: key, profileRevision: lease.profileRevision, visibilityRevision: lease.visibilityRevision,
                contextRevision: lease.contextRevision, authorityVersion: lease.authorityVersion,
                observedAt: now, validUntil: now.addingTimeInterval(calls == 1 ? firstLifetime : 300)),
                groupMember: value.groupMember, contactAlias: value.contactAlias)
        }
        return .init(presentations: denied ? [:] : [key: response],
            denials: denied ? Dictionary(uniqueKeysWithValues: keys.map { ($0, value.lease.authorityVersion) }) : [:],
                     serverNow: Date(), avatars: denied || response.view.avatar == nil || (omitFirstAvatar && calls == 1) ? [:] : [key: (omitFirstPlan && calls == 1) || omitAllPlans ? avatar.withoutDownloadPlan() : avatar])
    }
}
private actor ProfilePipelineBytes: ClientMediaByteTransfer {
    private var payload: Data?
    private var initialError: (any Error)?
    init(_ payload: Data, initialError: (any Error)?) { self.payload = payload; self.initialError = initialError }
    func upload(fileURL: URL, target: ClientMediaTransferTarget) throws { throw CancellationError() }
    func download(target: ClientMediaTransferTarget, destinationURL: URL) throws {
        if let error = initialError { initialError = nil; throw error }
        guard let payload else { throw CancellationError() }
        self.payload = nil
        try payload.write(to: destinationURL)
    }
}
private actor ProfileDecodeGate {
    var continuation: CheckedContinuation<Void, Never>?
    func wait(_ starts: AsyncStream<Void>.Continuation) async {
        await withCheckedContinuation { continuation = $0; starts.yield(()) }
    }
    func release() { continuation?.resume(); continuation = nil }
}
private struct NoProfileByteIO: ClientMediaDownloadTargetResolver, ClientMediaByteTransfer, GroupAvatarPresentationReading {
    func resolveDownloadTarget(mediaID: MediaID, message: MediaMessageLocation?) throws -> ClientMediaTransferTarget { throw CancellationError() }
    func upload(fileURL: URL, target: ClientMediaTransferTarget) throws { throw CancellationError() }
    func download(target: ClientMediaTransferTarget, destinationURL: URL) throws { throw CancellationError() }
    func readGroupAvatar(roomID: RoomID) throws -> GroupAvatarPresentation { throw GroupAvatarReadError.forbidden }
}

@MainActor @Observable private final class LocalProfileFirstPaintProbe {
    var visible = true
    var identities: [String?] = []
}
private struct LocalProfileFirstPaintHost: View {
    @Bindable var probe: LocalProfileFirstPaintProbe
    let key: ProfileViewLookupKey
    var body: some View {
        if probe.visible {
            AuthorizedPublicHandleView(key: key) { identity in probe.identities.append(identity?.displayName) }
        } else { Text("Other page") }
    }
}


extension ResourceAvatarAccess {
    init(mediaID: MediaID, variantID: ResourceVariantID, version: Int64,
         checksum: ResourceChecksum, plan: ResourceTransferPlan) throws {
        try self.init(mediaID: mediaID, variantID: variantID, version: version,
            checksum: checksum, byteCount: plan.expectedByteCount, plan: plan)
    }
}

extension PresentationAuthorityVersion {
    static func fixture(_ key: ProfileViewLookupKey, contextRevision: UInt64 = 0, controlSequence: UInt64 = 0,
                        permissionRevision: UInt64 = 0) -> Self {
        let room: RoomID?
        switch key.context {
        case .relationship: room = nil
        case .directConversation: room = try! RoomID("fixture-direct-room")
        case .room(let value), .groupJoinReview(let value): room = value
        }
        return try! .init(controlSequence: controlSequence, roomID: room,
            membershipRevision: room == nil ? 0 : contextRevision, permissionRevision: permissionRevision)
    }
}
extension PresentationAccessLease {
    init(actorUserID: UserID, deviceID: DeviceID, key: ProfileViewLookupKey,
         profileRevision: ProfileRevision, visibilityRevision: ProfileRevision,
         contextRevision: UInt64, observedAt: Date, validUntil: Date) throws {
        try self.init(actorUserID: actorUserID, deviceID: deviceID, key: key,
            profileRevision: profileRevision, visibilityRevision: visibilityRevision, contextRevision: key.context == .relationship ? 0 : contextRevision,
            authorityVersion: .fixture(key, contextRevision: contextRevision), observedAt: observedAt, validUntil: validUntil)
    }
}

extension ProfilePresentationBatch {
    init(presentations: [ProfileViewLookupKey: AuthorizedProfilePresentation], unavailable: Set<ProfileViewLookupKey>,
         serverNow: Date, avatars: [ProfileViewLookupKey: ResourceAvatarAccess] = [:], retryable: Set<ProfileViewLookupKey> = []) {
        self.init(presentations: presentations, denials: Dictionary(uniqueKeysWithValues: unavailable.map { ($0, .fixture($0)) }),
            serverNow: serverNow, avatars: avatars, retryable: retryable)
    }
}
