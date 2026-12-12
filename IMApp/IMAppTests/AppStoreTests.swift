import Foundation
import IMClientKit
@testable import IMClientRuntime
import IMCore
import os
import Testing
@testable import IMApp

@MainActor
struct AppStoreTests {
    @Test("实时启动任务结束后允许新的前台尝试")
    func completedRealtimeAttemptReleasesTheGate() {
        var gate = RealtimeAttemptGate()

        let first = gate.begin(ifApplicationActive: true)
        #expect(first != nil)
        guard let first else { return }
        #expect(gate.hasInFlightAttempt)
        let concurrentAttempt = gate.begin(ifApplicationActive: true)
        #expect(concurrentAttempt == nil)

        let released = gate.finish(generation: first)
        #expect(released)
        #expect(!gate.hasInFlightAttempt)
        let second = gate.begin(ifApplicationActive: true)
        #expect(second != nil)
        guard let second else { return }
        #expect(second > first)
    }

    @Test("已取消实时启动的迟到完成不能释放新任务")
    func staleRealtimeAttemptCompletionCannotReleaseNewAttempt() {
        var gate = RealtimeAttemptGate()

        let first = gate.begin(ifApplicationActive: true)
        #expect(first != nil)
        guard let first else { return }
        gate.cancel()
        let second = gate.begin(ifApplicationActive: true)
        #expect(second != nil)
        guard let second else { return }

        let staleCompletionWasIgnored = !gate.finish(generation: first)
        #expect(staleCompletionWasIgnored)
        #expect(gate.hasInFlightAttempt)
        #expect(gate.matchesCurrentGeneration(second))
        let currentCompletionReleasedGate = gate.finish(generation: second)
        #expect(currentCompletionReleasedGate)
    }

    @Test("旧登录尝试不能覆盖新的认证流程")
    func staleAuthenticationAttemptCannotOwnTheCurrentRoute() {
        var gate = AuthenticationAttemptGate()

        let first = gate.begin()
        let second = gate.begin()

        #expect(second > first)
        #expect(!gate.matchesCurrentGeneration(first))
        #expect(gate.matchesCurrentGeneration(second))
    }

    @Test("退出登录只允许一个端点删除与凭据清理流程")
    func signOutIsSingleFlight() {
        var gate = SignOutAttemptGate()

        let first = gate.begin()
        let duplicate = gate.begin()
        #expect(first)
        #expect(!duplicate)
        #expect(gate.isInFlight)

        gate.finish()
        #expect(!gate.isInFlight)
        let afterFinish = gate.begin()
        #expect(afterFinish)
    }

    @Test("UI test startup mode bypasses device state and remains signed out")
    func uiTestingStartupModeStaysSignedOut() async {
        let store = AppStore(startupMode: .uiTestingSignedOut)

        await store.restore()

        #expect(store.route == .signedOut)
        #expect(store.authenticationMessage == nil)
    }

    @Test("本地账号 UI 集成模式仅在显式恢复模式读取同一测试存储域")
    func uiTestingLiveLocalAccountModeDoesNotRestorePersistedSession() {
        #expect(AppStore.StartupMode.production.restoresPersistedSession)
        #expect(!AppStore.StartupMode.uiTestingSignedOut.restoresPersistedSession)
        #expect(!AppStore.StartupMode.uiTestingLiveLocalAccount.restoresPersistedSession)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountRestore.restoresPersistedSession)
        #expect(!AppStore.StartupMode.uiTestingLiveLocalAccountCleanup.restoresPersistedSession)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccount.needsRuntimeConfiguration)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountRestore.needsRuntimeConfiguration)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountCleanup.needsRuntimeConfiguration)
        #expect(!AppStore.StartupMode.uiTestingSignedOut.needsRuntimeConfiguration)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccount.usesLiveLocalAccountE2ETestScope)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountRestore.usesLiveLocalAccountE2ETestScope)
        #expect(AppStore.StartupMode.uiTestingLiveLocalAccountCleanup.usesLiveLocalAccountE2ETestScope)
        #expect(!AppStore.StartupMode.production.usesLiveLocalAccountE2ETestScope)
    }

    @Test("通知只交给当前账号，冷启动等待身份确认，退出后丢弃迟到的点击")
    func appStoreNotificationTapRouting() {
        let user = UserID(uuid: UUID())
        let signedIn = AppStore.Route.signedIn(userID: user.rawValue)
        let other = AppStore.Route.signedIn(userID: UserID(uuid: UUID()).rawValue)
        let room = RoomID(uuid: UUID())
        let message = MessageID(uuid: UUID())
        let alert = PushNotificationAlertPayload(userID: user, roomID: room, messageID: message, roomSequence: 12, isMention: false)
        var router = AccountNotificationRouting()
        router.receive(alert, identity: .launching)
        #expect(router.takeDestination(identity: .protectedDataUnavailable) == nil)
        #expect(router.pending == alert)
        router.updateIdentity(signedIn)
        #expect(router.takeDestination(identity: signedIn) == .init(roomID: room, messageID: message))
        #expect(router.pending == nil)
        #expect(router.shouldPresent(alert, identity: signedIn, visibleRoom: nil))
        #expect(!router.shouldPresent(alert, identity: signedIn, visibleRoom: room))
        #expect(!router.shouldPresent(alert, identity: other, visibleRoom: nil))
        #expect(!router.shouldPresent(alert, identity: other, visibleRoom: room))
        router.receive(alert, identity: .launching)
        router.updateIdentity(other)
        #expect(router.pending == nil)
        router.receive(alert, identity: signedIn)
        #expect(router.takeDestination(identity: other) == nil)
        #expect(router.pending == nil)
        let store = AppStore(startupMode: .uiTestingSignedOut)
        store.openConversationFromNotification(alert)
        #expect(store.pendingNotificationRoute == nil)
        #expect(!store.shouldPresentForegroundNotification(alert))
    }

    @Test("前台对账保留晚于本机已读水位的通知和缺少序号的通知")
    func deliveredNotificationsRequireReadEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let user = UserID(uuid: UUID())
        let room = RoomID(uuid: UUID())
        let local = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "account.sqlite"),
                                           installationBinding: .init(value: UUID()), userID: user)
        let center = InMemoryDeliveredNotificationCenter(initial: [
            .init(identifier: "read", roomID: room, messageID: nil, roomSequence: 5),
            .init(identifier: "new", roomID: room, messageID: nil, roomSequence: 6),
            .init(identifier: "unknown", roomID: room, messageID: nil, roomSequence: nil),
        ])
        let reconciler = DeliveredNotificationReconciler(center: center)
        await reconciler.reconcile(with: local)
        #expect(center.remainingIdentifiers == ["read", "new", "unknown"])
        let record = try ClientSyncRecord(sequence: 1, sourceEventID: .init(uuid: UUID()),
                                          projectionKind: "own_read_watermark",
                                          payload: testPersonalSyncPayloadData(projectionKind: "own_read_watermark", [
                                              "room_id": room.rawValue, "read_through_room_sequence": 5, "recorded_at_ms": 1_000,
                                          ]))
        _ = try await local.apply(ClientSyncBatch(generation: 1, records: [record], nextSyncToken: .init("read-token"),
                                                 receipt: .init("read-receipt"), hasMore: false, capabilityProfile: "base"))
        await reconciler.reconcile(with: local)
        #expect(center.remainingIdentifiers == ["new", "unknown"])
        try await local.close()
    }

    @Test("已送达通知对账在退出登录、推进已读水位与消息撤回时精确移除锁屏提醒")
    func deliveredNotificationLifecycleReconciliation() async throws {
        let roomA = RoomID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000801")!)
        let roomB = RoomID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000802")!)
        let msgA1 = MessageID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000811")!)
        let msgA2 = MessageID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000812")!)
        let msgB1 = MessageID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000821")!)
        let user = UserID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000899")!)

        let center = InMemoryDeliveredNotificationCenter(initial: [
            .init(
                identifier: "notif-a1",
                threadIdentifier: roomA.rawValue,
                userInfo: [
                    "im": [
                        "v": 1,
                        "user_id": user.rawValue,
                        "room_id": roomA.rawValue,
                        "message_id": msgA1.rawValue,
                        "room_sequence": 5,
                        "is_mention": false,
                    ],
                ]
            ),
            .init(
                identifier: "notif-a2",
                threadIdentifier: roomA.rawValue,
                userInfo: [
                    "im": [
                        "v": 1,
                        "user_id": user.rawValue,
                        "room_id": roomA.rawValue,
                        "message_id": msgA2.rawValue,
                        "room_sequence": 8,
                        "is_mention": true,
                    ],
                ]
            ),
            .init(
                identifier: "notif-b1",
                threadIdentifier: roomB.rawValue,
                userInfo: [
                    "im_room_id": roomB.rawValue,
                    "im_message_id": msgB1.rawValue,
                ]
            ),
        ])
        let reconciler = DeliveredNotificationReconciler(center: center)

        // 1. 阅读推进到序号 5：仅清理 roomA 中 <= 5 的 notif-a1，保留序号 8 的 notif-a2
        await reconciler.reconcileRead(roomID: roomA, readThroughSequence: 5)
        #expect(center.remainingIdentifiers == ["notif-a2", "notif-b1"])

        // 2. 收到消息撤回（msgA2）：精确清理 notif-a2
        await reconciler.reconcileWithdrawnMessage(msgA2)
        #expect(center.remainingIdentifiers == ["notif-b1"])

        // 3. 缺少消息序号的通知不能按房间推断为已读。
        await reconciler.reconcileRead(roomID: roomB, readThroughSequence: 10)
        #expect(center.remainingIdentifiers == ["notif-b1"])

        // 4. 退出登录清空全部已送达通知
        let store = AppStore(startupMode: .uiTestingSignedOut, deliveredNotifications: reconciler)
        await store.signOut()
        #expect(center.removeAllCallCount == 1)
        #expect(center.remainingIdentifiers.isEmpty)
    }
}

private final class InMemoryDeliveredNotificationCenter: DeliveredNotificationCenterProviding, @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<(items: [DeliveredNotificationDescriptor], removeAllCalls: Int)>

    init(initial: [DeliveredNotificationDescriptor]) {
        state = .init(initialState: (initial, 0))
    }

    var remainingIdentifiers: [String] {
        state.withLock { $0.items.map(\.identifier) }
    }

    var removeAllCallCount: Int {
        state.withLock { $0.removeAllCalls }
    }

    func deliveredDescriptors() async -> [DeliveredNotificationDescriptor] {
        state.withLock { $0.items }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        let toRemove = Set(identifiers)
        state.withLock { $0.items.removeAll { toRemove.contains($0.identifier) } }
    }

    func removeAllDeliveredNotifications() {
        state.withLock {
            $0.removeAllCalls += 1
            $0.items.removeAll()
        }
    }
}
