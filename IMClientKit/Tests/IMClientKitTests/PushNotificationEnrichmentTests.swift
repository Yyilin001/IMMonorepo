import Foundation
import IMClientKit
import IMClientPlatform
@testable import IMClientRuntime
import IMCore
import Testing
#if canImport(UserNotifications)
import UserNotifications
#endif

@Suite("Push notification enrichment and pullSecret lifecycle")
struct PushNotificationEnrichmentTests {
    private let userID = UserID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000901")!)
    private let deviceID = DeviceID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000902")!)
    private let roomID = RoomID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000903")!)
    private let messageID = MessageID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000904")!)
    private let baseURL = URL(string: "https://account.example")!

    @Test("alert payload parses opaque wire dictionary and deep-link targets")
    func parsesOpaqueAlertPayload() {
        let userInfo: [AnyHashable: Any] = [
            "aps": [
                "alert": ["title": "新消息", "body": "你收到了一条新消息"],
                "mutable-content": 1,
            ],
            "im": [
                "v": NSNumber(value: 1),
                "user_id": userID.rawValue.lowercased(),
                "room_id": roomID.rawValue.lowercased(),
                "message_id": messageID.rawValue.lowercased(),
                "room_sequence": NSNumber(value: 19),
                "is_mention": NSNumber(value: true),
            ],
        ]

        let parsed = PushNotificationAlertPayload(userInfo: userInfo)
        #expect(parsed == PushNotificationAlertPayload(
            userID: userID,
            roomID: roomID,
            messageID: messageID,
            roomSequence: 19,
            isMention: true
        ))
        #expect(PushNotificationAlertPayload.targetRoomID(from: userInfo) == roomID)
        #expect(PushNotificationAlertPayload.targetMessageID(from: userInfo) == messageID)
    }

    @Test("group mention enrichment applies resolved title, sender subtitle, mention prefix and muted sound policy")
    func enrichesGroupMentionNotification() async throws {
        let credential = try NotificationServiceCredential(
            userID: userID,
            deviceID: deviceID,
            accountBaseURL: baseURL,
            pullSecret: NotificationServiceCredential.generatePullSecret()
        )
        let store = InMemoryNotificationCredentialStore(credential: credential)
        let resolver = StubClientNotificationResolver(
            response: .init(
                roomKind: .group,
                title: "核心架构组",
                subtitle: "张工",
                body: "请看一下离线推送变更",
                isWithdrawn: false,
                isRoomMuted: true,
                badgeCount: 7
            )
        )
        let enricher = PushNotificationContentEnricher(credentialStore: store, resolver: resolver)

        let enriched = try #require(await enricher.enrich(
            userInfo: makeUserInfo(isMention: true),
            fallbackTitle: "新消息",
            fallbackBody: "有人在会话中提及了你"
        ))

        #expect(enriched.title == "核心架构组")
        #expect(enriched.subtitle == "张工")
        #expect(enriched.body == "[有人@你] 请看一下离线推送变更")
        #expect(enriched.threadIdentifier == roomID.rawValue)
        #expect(enriched.roomID == roomID)
        #expect(enriched.messageID == messageID)
        #expect(enriched.shouldSilenceSound == true)
        #expect(enriched.badgeCount == 7)
    }

    @Test("missing credential, mismatched account or timeout safely degrades to fallback alert without losing deep link")
    func degradesGracefullyOnFailureOrAccountMismatch() async throws {
        let wrongUserCredential = try NotificationServiceCredential(
            userID: UserID(uuid: UUID()),
            deviceID: deviceID,
            accountBaseURL: baseURL,
            pullSecret: NotificationServiceCredential.generatePullSecret()
        )
        let mismatchedEnricher = PushNotificationContentEnricher(
            credentialStore: InMemoryNotificationCredentialStore(credential: wrongUserCredential),
            resolver: FailingClientNotificationResolver()
        )
        let fallback = try #require(await mismatchedEnricher.enrich(
            userInfo: makeUserInfo(isMention: false),
            fallbackTitle: "新消息",
            fallbackBody: "你收到了一条新消息"
        ))
        #expect(fallback.title == "新消息")
        #expect(fallback.subtitle == "")
        #expect(fallback.body == "你收到了一条新消息")
        #expect(fallback.threadIdentifier == roomID.rawValue)
        #expect(fallback.roomID == roomID)
        #expect(fallback.shouldSilenceSound == false)

        let validCredential = try NotificationServiceCredential(
            userID: userID,
            deviceID: deviceID,
            accountBaseURL: baseURL,
            pullSecret: NotificationServiceCredential.generatePullSecret()
        )
        let timedOutEnricher = PushNotificationContentEnricher(
            credentialStore: InMemoryNotificationCredentialStore(credential: validCredential),
            resolver: HangingClientNotificationResolver(),
            timeout: .milliseconds(40)
        )
        let timedOutFallback = try #require(await timedOutEnricher.enrich(
            userInfo: makeUserInfo(isMention: true),
            fallbackTitle: "",
            fallbackBody: ""
        ))
        #expect(timedOutFallback.title == "新消息")
        #expect(timedOutFallback.body == "有人在会话中提及了你")
        #expect(timedOutFallback.roomID == roomID)
    }

    @Test("PushIntentReconciler generates, reuses and deletes pullSecret across enable, token rotation and sign-out")
    func reconcilerManagesPullSecretLifecycle() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "push-pull-secret-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let scope = try PushIntentScope(
            userID: userID,
            deviceID: deviceID,
            installation: LocalInstallationBinding(value: UUID())
        )
        let localStore = try GRDBLocalSyncStore(
            databaseURL: url,
            installationBinding: scope.installation,
            userID: scope.userID
        )
        let credentialStore = InMemoryNotificationCredentialStore(credential: nil)
        let remote = RecordingPullSecretIntentPublisher()
        let reconciler = try await PushIntentReconciler.activate(
            store: localStore,
            transport: remote,
            scope: scope,
            initialPreference: true,
            notificationCredentials: credentialStore,
            accountBaseURL: baseURL
        )

        try await reconciler.receiveToken(provider: .apns, environment: .production, value: String(repeating: "a", count: 64))
        for _ in 0..<3 { _ = try await reconciler.flushOnce() }

        let firstSaved = try #require(await credentialStore.load())
        #expect(firstSaved.userID == userID)
        #expect(firstSaved.deviceID == deviceID)
        #expect(firstSaved.accountBaseURL == baseURL)
        #expect(await remote.lastPullSecret == firstSaved.pullSecret)

        try await reconciler.receiveToken(provider: .apns, environment: .production, value: String(repeating: "b", count: 64))
        _ = try await reconciler.flushOnce()
        #expect(await remote.lastPullSecret == firstSaved.pullSecret)

        try await reconciler.prepareSignOut()
        #expect(await credentialStore.load() == nil)
        _ = try await reconciler.flushOnce()
        #expect(await remote.lastEnabled == false)
        #expect(await remote.lastPullSecret == nil)

        await reconciler.stop()
        try await localStore.close()
    }

    #if canImport(UserNotifications)
    @Test("delivery coordinator isolates concurrent out-of-order notifications and drains pending slots on expiration")
    func deliveryCoordinatorIsolatesConcurrentNotificationsAndDrainsOnExpiry() async throws {
        let credential = try NotificationServiceCredential(
            userID: userID,
            deviceID: deviceID,
            accountBaseURL: baseURL,
            pullSecret: NotificationServiceCredential.generatePullSecret()
        )
        let store = InMemoryNotificationCredentialStore(credential: credential)
        let firstMsgID = MessageID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000911")!)
        let secondMsgID = MessageID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000912")!)
        let thirdMsgID = MessageID(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000913")!)

        let resolver = ControlledClientNotificationResolver()
        let enricher = PushNotificationContentEnricher(
            credentialStore: store,
            resolver: resolver,
            timeout: .seconds(30)
        )
        let coordinator = PushNotificationDeliveryCoordinator()

        func makeRequest(id: String, msgID: MessageID, fallbackBody: String) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.title = "新消息"
            content.body = fallbackBody
            content.userInfo = [
                "im": [
                    "v": 1,
                    "user_id": userID.rawValue,
                    "room_id": roomID.rawValue,
                    "message_id": msgID.rawValue,
                    "room_sequence": 42,
                    "is_mention": false,
                ],
            ]
            return UNNotificationRequest(identifier: id, content: content, trigger: nil)
        }

        let results = Lock<[String: (title: String, body: String, deepLinkMsg: String?, badge: Int?)]>(initialState: [:])
        let (doneStream, doneCont) = AsyncStream<String>.makeStream()

        coordinator.deliver(
            request: makeRequest(id: "req-1", msgID: firstMsgID, fallbackBody: "兜底一"),
            enricher: enricher
        ) { delivered in
            results.withLock {
                $0["req-1"] = (
                    delivered.title,
                    delivered.body,
                    delivered.userInfo[PushNotificationAlertPayload.deepLinkMessageIDKey] as? String,
                    delivered.badge?.intValue
                )
            }
            doneCont.yield("req-1")
        }

        coordinator.deliver(
            request: makeRequest(id: "req-2", msgID: secondMsgID, fallbackBody: "兜底二"),
            enricher: enricher
        ) { delivered in
            results.withLock {
                $0["req-2"] = (
                    delivered.title,
                    delivered.body,
                    delivered.userInfo[PushNotificationAlertPayload.deepLinkMessageIDKey] as? String,
                    delivered.badge?.intValue
                )
            }
            doneCont.yield("req-2")
        }

        coordinator.deliver(
            request: makeRequest(id: "req-3", msgID: thirdMsgID, fallbackBody: "兜底三"),
            enricher: enricher
        ) { delivered in
            results.withLock {
                $0["req-3"] = (
                    delivered.title,
                    delivered.body,
                    delivered.userInfo[PushNotificationAlertPayload.deepLinkMessageIDKey] as? String,
                    delivered.badge?.intValue
                )
            }
            doneCont.yield("req-3")
        }

        await resolver.waitUntilPending(count: 3)
        #expect(coordinator.inFlightCount == 3)

        // 故意让后到达的 req-2 先于 req-1 返回，验证不会串台或吞掉 req-1 回调。
        await resolver.resume(
            messageID: secondMsgID,
            with: .init(roomKind: .direct, title: "李四", subtitle: nil, body: "第二条正文", isWithdrawn: false, isRoomMuted: false, badgeCount: 4)
        )
        var iterator = doneStream.makeAsyncIterator()
        let firstCompleted = await iterator.next()
        #expect(firstCompleted == "req-2")

        await resolver.resume(
            messageID: firstMsgID,
            with: .init(roomKind: .direct, title: "张三", subtitle: nil, body: "第一条正文", isWithdrawn: false, isRoomMuted: false, badgeCount: 3)
        )
        let secondCompleted = await iterator.next()
        #expect(secondCompleted == "req-1")

        // req-3 仍在途时触发系统超时排空，验证立即回退兜底文案并保留跳转元数据。
        coordinator.expireAll()
        let thirdCompleted = await iterator.next()
        #expect(thirdCompleted == "req-3")
        #expect(coordinator.inFlightCount == 0)

        let snapshot = results.withLock { $0 }
        #expect(snapshot["req-1"]?.title == "张三")
        #expect(snapshot["req-1"]?.body == "第一条正文")
        #expect(snapshot["req-1"]?.deepLinkMsg == firstMsgID.rawValue)
        #expect(snapshot["req-1"]?.badge == 3)

        #expect(snapshot["req-2"]?.title == "李四")
        #expect(snapshot["req-2"]?.body == "第二条正文")
        #expect(snapshot["req-2"]?.deepLinkMsg == secondMsgID.rawValue)
        #expect(snapshot["req-2"]?.badge == 4)

        #expect(snapshot["req-3"]?.title == "新消息")
        #expect(snapshot["req-3"]?.body == "兜底三")
        #expect(snapshot["req-3"]?.deepLinkMsg == thirdMsgID.rawValue)
        #expect(snapshot["req-3"]?.badge == nil)
    }
    #endif

    private func makeUserInfo(isMention: Bool) -> [AnyHashable: Any] {
        [
            "im": [
                "v": 1,
                "user_id": userID.rawValue,
                "room_id": roomID.rawValue,
                "message_id": messageID.rawValue,
                "room_sequence": 7,
                "is_mention": isMention,
            ],
        ]
    }
}

private actor InMemoryNotificationCredentialStore: NotificationServiceCredentialStoring {
    private var current: NotificationServiceCredential?

    init(credential: NotificationServiceCredential?) {
        self.current = credential
    }

    func load() -> NotificationServiceCredential? { current }
    func save(_ credential: NotificationServiceCredential) { current = credential }
    func delete() { current = nil }
}

private struct StubClientNotificationResolver: PushNotificationResolving {
    let response: ClientResolvedPushNotification

    func resolve(
        credential _: NotificationServiceCredential,
        roomID _: RoomID,
        messageID _: MessageID,
        deadline _: ContinuousClock.Instant?
    ) -> ClientResolvedPushNotification {
        response
    }
}

private struct FailingClientNotificationResolver: PushNotificationResolving {
    func resolve(
        credential _: NotificationServiceCredential,
        roomID _: RoomID,
        messageID _: MessageID,
        deadline _: ContinuousClock.Instant?
    ) throws -> ClientResolvedPushNotification {
        throw ClientPushNotificationResolveError.unauthorized
    }
}

private struct HangingClientNotificationResolver: PushNotificationResolving {
    func resolve(
        credential _: NotificationServiceCredential,
        roomID _: RoomID,
        messageID _: MessageID,
        deadline _: ContinuousClock.Instant?
    ) async throws -> ClientResolvedPushNotification {
        try await Task.sleep(for: .seconds(5))
        throw ClientPushNotificationResolveError.timedOut
    }
}

private actor ControlledClientNotificationResolver: PushNotificationResolving {
    private var continuations: [MessageID: CheckedContinuation<ClientResolvedPushNotification, any Error>] = [:]
    private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func resolve(
        credential _: NotificationServiceCredential,
        roomID _: RoomID,
        messageID: MessageID,
        deadline _: ContinuousClock.Instant?
    ) async throws -> ClientResolvedPushNotification {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                continuations[messageID] = continuation
                notifyWaiters()
            }
        } onCancel: {
            Task { await self.cancel(messageID: messageID) }
        }
    }

    func waitUntilPending(count: Int) async {
        if continuations.count >= count { return }
        await withCheckedContinuation { continuation in
            waiters.append((count, continuation))
        }
    }

    func resume(messageID: MessageID, with response: ClientResolvedPushNotification) {
        if let continuation = continuations.removeValue(forKey: messageID) {
            continuation.resume(returning: response)
        }
    }

    private func cancel(messageID: MessageID) {
        if let continuation = continuations.removeValue(forKey: messageID) {
            continuation.resume(throwing: CancellationError())
        }
    }

    private func notifyWaiters() {
        var remaining: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if continuations.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }
}

private actor RecordingPullSecretIntentPublisher: ClientPushIntentPublishing {
    private var epoch: UInt64 = 0
    var lastEnabled = false
    var lastPullSecret: String?

    func intentEpoch(deviceID _: DeviceID) -> UInt64 { epoch }

    func claimIntentSession(deviceID _: DeviceID, claim: PushIntentSessionClaim) -> UInt64 {
        epoch = claim.expectedEpoch + 1
        return epoch
    }

    func publishIntent(deviceID _: DeviceID, version _: PushIntentVersion, intent: ClientPushIntent) {
        switch intent {
        case .disabled:
            lastEnabled = false
            lastPullSecret = nil
        case .enabled(_, _, _, let pullSecret):
            lastEnabled = true
            lastPullSecret = pullSecret
        }
    }
}
