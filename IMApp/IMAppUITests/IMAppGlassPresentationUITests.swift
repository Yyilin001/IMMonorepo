import XCTest
import UIKit

final class IMAppGlassPresentationUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    private func launch(_ screen: String = "messages", extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-v2-mock-preview", "-v2-mock-hide-controls", "-v2-mock-screen", screen] + extraArguments
        app.launch()
        return app
    }

    @MainActor
    private func tabItems(_ title: String, in app: XCUIApplication) -> XCUIElementQuery {
        // Native tabs are buttons on iPhone and floating item cells on iPad.
        app.descendants(matching: .any).matching(identifier: title).matching(
            NSPredicate(format: "elementType == %@ OR elementType == %@",
                NSNumber(value: XCUIElement.ElementType.button.rawValue),
                NSNumber(value: XCUIElement.ElementType.cell.rawValue))
        )
    }

    @MainActor
    func testContactsGroupsNavigateToChatSettingsAndBackToDirectory() {
        let app = launch("contacts")
        let entry = app.buttons["v2.contacts.groups"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10)); entry.tap()
        let room = app.buttons["v2.groups.room.00000000-0000-0000-0000-000000000106"]
        XCTAssertTrue(room.waitForExistence(timeout: 10))
        let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.lifetime = .keepAlways; add(screenshot)
        room.tap()
        let tools = app.buttons["v2.conversation.detail.tools"]
        XCTAssertTrue(tools.waitForExistence(timeout: 5)); tools.tap()
        XCTAssertTrue(app.navigationBars["群聊设置"].waitForExistence(timeout: 5))
        app.navigationBars["群聊设置"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(tools.waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(room.waitForExistence(timeout: 5))
        app.navigationBars["我的群组"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        let contactsIsSelected = tabItems("联系人", in: app).allElementsBoundByIndex
            .contains { $0.isSelected }
        XCTAssertTrue(contactsIsSelected)
    }

    @MainActor
    func testConversationPerformanceLabRunsBothScalesAndReturnsToInbox() {
        let app = launch()
        let entry = app.buttons["v2.conversation.performance.open"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        app.buttons["v2.performance.duration"].tap()
        app.buttons["60 秒"].tap()
        let start = app.buttons["v2.performance.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let phase = app.staticTexts["v2.performance.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 5))
        XCTAssertTrue(app.collectionViews["v2.performance.list"].waitForExistence(timeout: 5))
        app.buttons["v2.performance.stop"].tap()
        XCTAssertEqual(phase.label, "已停止")
        app.buttons["v2.performance.configure"].tap()

        app.buttons["v2.performance.scenario"].tap()
        app.buttons["大列表跳转浏览"].tap()
        app.buttons["v2.performance.duration"].tap()
        app.buttons["5 秒"].tap()
        start.tap()
        XCTAssertTrue(app.collectionViews["v2.performance.list"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["v2.performance.configure"].waitForExistence(timeout: 12))
        XCTAssertEqual(phase.label, "测试完成")
        XCTAssertTrue(app.staticTexts["v2.performance.events"].label.contains("已投递"))
        app.buttons["v2.performance.configure"].tap()
        app.navigationBars["本地性能测试配置"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["v2.conversation.group.00000000-0000-0000-0000-000000000101"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testPerformanceListOpensBoundChatAndResumesAfterBack() {
        let app = launch()
        app.buttons["v2.conversation.performance.open"].tap()
        app.buttons["v2.performance.scenario"].tap()
        app.buttons["群聊消息突发"].tap()
        app.buttons["v2.performance.start"].tap()
        let row = app.buttons["v2.performance.room.2"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let header = app.navigationBars["模拟会话 3"]
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        let draft = app.textFields["v2.message.draft"]
        draft.tap()
        draft.typeText("lab-only text")
        app.buttons["v2.message.send"].tap()
        XCTAssertTrue(app.staticTexts["lab-only text"].waitForExistence(timeout: 5))
        header.buttons.element(boundBy: 0).tap()
        let phase = app.staticTexts["v2.performance.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 5))
        XCTAssertEqual(phase.label, "测试中")
        app.buttons["v2.performance.stop"].tap()
        row.tap()
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["lab-only text"].waitForExistence(timeout: 5))
        header.buttons.element(boundBy: 0).tap()
        XCTAssertEqual(phase.label, "已停止")
    }

    @MainActor
    func testOpenArchiveKeepsItsOwnerDuringLiveGrowth() {
        assertLiveSwipeOwner(scenario: "持续新增会话")
    }

    @MainActor
    func testOpenArchiveKeepsItsOwnerDuringBursts() {
        assertLiveSwipeOwner(scenario: "群聊消息突发")
    }

    @MainActor
    private func assertLiveSwipeOwner(scenario: String) {
        let app = launch()
        app.buttons["v2.conversation.performance.open"].tap()
        app.buttons["v2.performance.scenario"].tap()
        app.buttons[scenario].tap()
        if scenario == "持续新增会话" {
            app.buttons["v2.performance.rate"].tap()
            app.buttons["20"].tap()
        }
        app.buttons["v2.performance.duration"].tap()
        app.buttons["60 秒"].tap()
        app.buttons["v2.performance.start"].tap()
        let list = app.collectionViews["v2.performance.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let slot = list.cells.element(boundBy: 1)
        XCTAssertTrue(slot.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let archive = app.buttons["隐藏"]
        for _ in 0..<4 where !archive.exists {
            // Resolve the visible position again if a live insertion interrupted the gesture.
            slot.swipeLeft()
            if archive.waitForExistence(timeout: 2) { break }
        }
        XCTAssertTrue(archive.exists)
        let owner = slot.identifier
        XCTAssertTrue(owner.hasPrefix("v2.performance.cell."))
        let events = app.staticTexts["v2.performance.events"]
        let before = events.label
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", before), object: events)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 4), .completed)
        XCTAssertEqual(slot.identifier, owner)
        archive.tap()
        XCTAssertTrue(list.cells[owner].waitForNonExistence(timeout: 3))
        if scenario == "群聊消息突发" {
            XCTAssertTrue(events.label.contains("99"))
        }
    }

    @MainActor
    func testPerformanceListSwipesPinMuteAndArchiveTheBoundRow() {
        let app = launch()
        app.buttons["v2.conversation.performance.open"].tap()
        app.buttons["v2.performance.start"].tap()
        let list = app.collectionViews["v2.performance.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        app.buttons["v2.performance.stop"].tap()

        list.cells.element(boundBy: 2).swipeRight()
        app.buttons["置顶"].tap()
        let first = list.cells.element(boundBy: 0)
        first.swipeRight()
        XCTAssertTrue(app.buttons["取消置顶"].waitForExistence(timeout: 5))
        app.buttons["取消置顶"].tap()
        first.swipeLeft()
        app.buttons["免打扰"].tap()
        first.swipeLeft()
        XCTAssertTrue(app.buttons["恢复提醒"].waitForExistence(timeout: 5))
        app.buttons["隐藏"].tap()
        XCTAssertTrue(app.staticTexts["v2.performance.events"].label.contains("99"))
    }

    @MainActor
    func testFilteringConversationSlotsPreservesRowActionsAndNavigation() {
        let app = launch()
        let query = app.textFields["v2.conversation.summary-search"]
        let first = app.buttons["v2.conversation.group.00000000-0000-0000-0000-000000000101"]
        let filtered = app.buttons["v2.conversation.group.00000000-0000-0000-0000-000000000103"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        query.tap()
        query.typeText("iOS")
        XCTAssertTrue(first.waitForNonExistence(timeout: 5))
        XCTAssertTrue(filtered.exists)
        // Slot zero previously held a pinned room. Its menu must now target the unpinned room.
        filtered.swipeRight()
        XCTAssertTrue(app.buttons["置顶"].waitForExistence(timeout: 5))
        filtered.tap()
        filtered.press(forDuration: 1)
        let pinMenu = app.buttons["会话置顶"]
        XCTAssertTrue(pinMenu.waitForExistence(timeout: 5))
        pinMenu.tap()
        XCTAssertTrue(app.buttons["置顶会话"].waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.8)).tap()
        filtered.tap()
        XCTAssertTrue(app.navigationBars["iOS 开发交流"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testInboxHorizontalActionsAndVerticalScroll() {
        let app = launch(extraArguments: ["-v2-mock-long-inbox"])
        let first = app.buttons["v2.conversation.group.00000000-0000-0000-0000-000000000101"]
        let fourth = app.buttons["v2.conversation.group.00000000-0000-0000-0000-000000000104"]
        XCTAssertTrue(fourth.waitForExistence(timeout: 10))
        fourth.swipeLeft()
        XCTAssertTrue(app.buttons["免打扰"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["隐藏"].isHittable)
        fourth.tap()
        XCTAssertTrue(app.buttons["隐藏"].waitForNonExistence(timeout: 5))
        // Start on a swipe-enabled row, not in the margin outside the list.
        let start = fourth.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        let end = first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        start.press(forDuration: 0.05, thenDragTo: end)
        let scrolled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !first.isHittable }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [scrolled], timeout: 5), .completed)
        XCTAssertTrue(app.navigationBars["消息"].exists)
    }

    @MainActor
    func testGroupDirectorySearchAndEmptyState() {
        let app = launch("contacts")
        let entry = app.buttons["v2.contacts.groups"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10)); entry.tap()
        let query = app.textFields["v2.groups.search"]
        XCTAssertTrue(query.waitForExistence(timeout: 5)); query.tap(); query.typeText("iOS")
        XCTAssertTrue(app.buttons["v2.groups.room.00000000-0000-0000-0000-000000000103"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["v2.groups.room.00000000-0000-0000-0000-000000000101"].exists)
        app.buttons["v2.groups.search.clear"].tap(); query.typeText("zzznomatch")
        XCTAssertTrue(app.staticTexts["未找到群组"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testGroupCreationFromContactsCanCancelWithoutChangingNavigation() {
        let app = launch("contacts")
        let entry = app.buttons["v2.contacts.groups"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10)); entry.tap()
        let create = app.buttons["v2.groups.create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5)); create.tap()
        let title = app.textFields["v2.conversation.group-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["v2.conversation.group-submit"].isEnabled)
        title.tap(); title.typeText("Test group")
        XCTAssertTrue(app.buttons["v2.conversation.group-submit"].isEnabled)
        XCTAssertTrue(app.buttons["从好友中选择"].exists)
        app.buttons["v2.conversation.group-cancel"].tap()
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        XCTAssertEqual(app.sheets.count, 0)
    }

    @MainActor
    func testCreateGroupOpensChatAndReturnsToContactsGroupDirectory() {
        let app = XCUIApplication()
        app.launchArguments = ["-v2-mock-preview", "-v2-mock-hide-controls", "-v2-mock-screen", "contacts", "-v2-mock-group-queued"]
        app.launch()
        let entry = app.buttons["v2.contacts.groups"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10)); entry.tap()
        let create = app.buttons["v2.groups.create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5)); create.tap()
        let title = app.textFields["v2.conversation.group-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5)); title.tap(); title.typeText("My new group")
        app.buttons["v2.conversation.group-submit"].tap()
        XCTAssertTrue(app.textFields["v2.message.draft"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.sheets.count, 0)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["v2.groups.room.00000000-0000-0000-0000-000000000105"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["My new group"].exists)
        app.buttons["v2.groups.create"].tap()
        XCTAssertTrue(app.textFields["v2.conversation.group-title"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["v2.conversation.group-feedback"].exists)
    }

    @MainActor
    func testGroupCreationUsesSelectedMembersAndCompactHandleEntry() {
        let app = launch("contacts")
        let groups = app.buttons["v2.contacts.groups"]
        XCTAssertTrue(groups.waitForExistence(timeout: 10)); groups.tap()
        app.buttons["v2.groups.create"].tap()
        XCTAssertFalse(app.textViews["v2.conversation.group-members"].exists)
        XCTAssertFalse(app.staticTexts["v2.conversation.group-feedback"].exists)
        app.buttons["通过公开 ID 添加"].tap()
        let handle = app.textFields["v2.conversation.group-members"]
        XCTAssertTrue(handle.waitForExistence(timeout: 5)); handle.tap(); handle.typeText("@alice\n")
        app.buttons["添加成员"].tap()
        let remove = app.buttons["移除 @alice"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5)); remove.tap()
        XCTAssertTrue(app.staticTexts["尚未选择成员"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.lifetime = .keepAlways; add(screenshot)
    }

    @MainActor
    func testGroupMembersSeparateManagementFromMemberRows() {
        let app = launch()
        let room = app.buttons["v2.conversation.group.00000000-0000-0000-0000-000000000101"]
        XCTAssertTrue(room.waitForExistence(timeout: 10)); room.tap()
        app.buttons["v2.conversation.detail.tools"].tap()
        app.swipeUp()
        let members = app.buttons["v2.group.members"]
        XCTAssertTrue(members.waitForExistence(timeout: 5)); members.tap()
        let actions = app.buttons["v2.group.member.actions.00000000-0000-0000-0000-000000000201"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["v2.group.members.add-input"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot()); screenshot.lifetime = .keepAlways; add(screenshot)
        actions.tap()
        app.buttons["移出群聊"].tap()
        XCTAssertTrue(app.alerts["移出这位成员？"].waitForExistence(timeout: 5))
        app.alerts.buttons["取消"].tap()
        app.buttons["v2.group.members.add-open"].tap()
        XCTAssertTrue(app.textFields["v2.group.members.add-input"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["从好友中选择"].exists)
    }

    @MainActor
    func testChatToolsNavigateDirectlyToGroupedSettingsAndBack() {
        let app = launch()
        let room = "00000000-0000-0000-0000-000000000101"
        let conversation = app.buttons["v2.conversation.group.\(room)"]
        XCTAssertTrue(conversation.waitForExistence(timeout: 10))
        conversation.tap()
        let tools = app.buttons["v2.conversation.detail.tools"]
        XCTAssertTrue(tools.waitForExistence(timeout: 10))
        tools.tap()
        let settings = app.navigationBars["群聊设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(app.sheets.count, 0)
        XCTAssertFalse(app.buttons["v2.message.forward.begin"].exists)
        XCTAssertTrue(app.switches["v2.chat-settings.pin"].exists)
        XCTAssertTrue(app.switches["v2.chat-settings.archive"].exists)
        let image = XCTAttachment(screenshot: app.screenshot()); image.lifetime = .keepAlways; add(image)
        app.swipeUp()
        XCTAssertTrue(app.buttons["v2.group.members"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["v2.group.announcement"].exists)
        settings.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(tools.waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["v2.message.draft"].exists)
    }

    @MainActor
    func testSettingsSearchCanCancelAndThenLocateAChatMessage() {
        let app = XCUIApplication()
        app.launchArguments = ["-v2-mock-preview", "-v2-mock-hide-controls", "-v2-mock-screen", "messages", "-v2-mock-search"]
        app.launch()
        let room = "00000000-0000-0000-0000-000000000101"
        let conversation = app.buttons["v2.conversation.group.\(room)"]
        XCTAssertTrue(conversation.waitForExistence(timeout: 10)); conversation.tap()
        let tools = app.buttons["v2.conversation.detail.tools"]
        XCTAssertTrue(tools.waitForExistence(timeout: 10)); tools.tap()
        let search = app.buttons["v2.message.search.current-room"]
        XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap()
        let query = app.textFields["v2.message.search.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        app.navigationBars["搜索消息"].buttons["关闭"].tap()
        XCTAssertTrue(app.navigationBars["群聊设置"].waitForExistence(timeout: 5))
        search.tap()
        XCTAssertTrue(query.waitForExistence(timeout: 5)); query.tap(); query.typeText("布局")
        let result = app.buttons["v2.message.search.result.mock-message-2"]
        XCTAssertTrue(result.waitForExistence(timeout: 5)); result.tap()
        XCTAssertTrue(tools.waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["群聊设置"].exists)
        XCTAssertFalse(query.exists)
        XCTAssertTrue(app.textFields["v2.message.draft"].exists)
    }

    @MainActor
    func testRoundUnreadBadgeAndCompactComposerCanSend() {
        let app = launch()
        let room = "00000000-0000-0000-0000-000000000101"
        let badge = app.descendants(matching: .any)["v2.conversation.unread.\(room)"]
        XCTAssertTrue(badge.waitForExistence(timeout: 10))
        XCTAssertEqual(badge.frame.width, badge.frame.height, accuracy: 1)
        XCTAssertTrue(tabItems("消息", in: app).allElementsBoundByIndex
            .contains { $0.isSelected && $0.isHittable })
        app.buttons["v2.conversation.group.\(room)"].tap()
        let draft = app.textFields["v2.message.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        XCTAssertLessThan(draft.frame.height, 65)
        // A pushed chat must not leave the selected root tab interactive.
        XCTAssertFalse(["消息", "联系人", "我的"].contains { title in
            tabItems(title, in: app).allElementsBoundByIndex
                .contains { $0.isSelected && $0.isHittable }
        })
        XCTAssertFalse(app.buttons["v2.message.reply.mock-message-0"].exists)
        app.staticTexts["大家早上好！我们今天一起看一下新的界面。"].press(forDuration: 1)
        let reply = app.buttons["v2.message.reply.mock-message-0"]
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        reply.tap()
        XCTAssertTrue(app.buttons["v2.message.reply.cancel"].waitForExistence(timeout: 5))
        app.buttons["v2.message.reply.cancel"].tap()
        draft.tap()
        draft.typeText("Glass mock send")
        app.buttons["v2.message.send"].tap()
        XCTAssertTrue(app.staticTexts["Glass mock send"].waitForExistence(timeout: 10))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testShortChatKeepsLastRowAboveKeyboardOnOpenAndClose() {
        let app = launch("chat")
        let input = app.textFields["v2.message.draft"]
        let tail = app.descendants(matching: .any)["v2.message.row.mock-message-4"].firstMatch
        XCTAssertTrue(tail.waitForExistence(timeout: 10))
        let gap = input.frame.minY - tail.frame.maxY
        XCTAssertTrue((0...60).contains(gap), "Short conversation bottom gap \(gap)")
        input.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertEqual(input.frame.minY - tail.frame.maxY, gap, accuracy: 5)
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 8, dy: (app.navigationBars.firstMatch.frame.maxY + input.frame.minY) / 2)).tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.frame.minY - tail.frame.maxY, gap, accuracy: 5)
    }

    @MainActor
    func testKeyboardResizeKeepsBottomGapAndHistoryPosition() {
        XCUIDevice.shared.orientation = .portrait
        let app = launch("chat", extraArguments: ["-v2-mock-incoming-controls"])
        let input = app.textFields["v2.message.draft"]
        let list = app.scrollViews["v2.message.list"]
        let keyboard = app.keyboards.firstMatch
        let receive = app.buttons["mock.receive-messages"]
        XCTAssertTrue(receive.waitForExistence(timeout: 10))
        receive.tap()
        let last = app.staticTexts["实时接收测试消息 17"]
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        let gap = input.frame.minY - last.frame.maxY
        XCTAssertTrue((0...100).contains(gap), "Initial gap \(gap)")
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        let openGap = input.frame.minY - last.frame.maxY
        XCTAssertEqual(openGap, gap, accuracy: 5)
        input.typeText("Keep this draft")

        // Pull the keyboard down with the list and keep the unsubmitted draft.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: app.frame.midX, dy: input.frame.minY - 72))
        let to = origin.withOffset(CGVector(dx: app.frame.midX, dy: app.frame.maxY - 28))
        from.press(forDuration: 0.08, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.15)
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "Keep this draft")

        let first = app.staticTexts["大家早上好！我们今天一起看一下新的界面。"]
        for _ in 0..<5 {
            if first.exists && first.isHittable { break }
            list.swipeDown(velocity: .fast)
        }
        XCTAssertTrue(first.isHittable)
        let historyY = first.frame.minY
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertEqual(first.frame.minY, historyY, accuracy: 3)
        XCTAssertFalse(last.exists && last.isHittable)
        let evidence = XCTAttachment(string: "bottom gap closed=\(gap) open=\(openGap) pt; history before=\(historyY) after=\(first.frame.minY) pt")
        evidence.name = "Keyboard scroll positions"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    @MainActor
    func testMessagesScrollBehindFloatingComposerAndClearItAtTheBottom() {
        XCUIDevice.shared.orientation = .portrait
        let app = launch("chat", extraArguments: ["-v2-mock-paged-history"])
        let list = app.scrollViews["v2.message.list"]
        let draft = app.textFields["v2.message.draft"]
        let send = app.buttons["v2.message.send"]
        let tail = app.descendants(matching: .any)["v2.message.row.history-30"].firstMatch
        let body = app.descendants(matching: .any)["v2.message.body.history-30"].firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        func waitForTailAbove(_ top: XCUIElement, inset: CGFloat) {
            let clear = NSPredicate { _, _ in
                tail.exists && list.frame.intersects(tail.frame) && tail.frame.maxY <= top.frame.minY - inset
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: clear, object: nil)], timeout: 5),
                           .completed, "tail=\(tail.frame), composer control=\(top.frame)")
            XCTAssertTrue(body.isHittable)
        }
        waitForTailAbove(send, inset: 4)
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.45))
        let distance = send.frame.midY - body.frame.midY
        start.press(forDuration: 0.12, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                    withVelocity: .slow, thenHoldForDuration: 0.4)
        let behind = body.frame.intersection(CGRect(x: draft.frame.minX, y: send.frame.minY,
                                                   width: draft.frame.width, height: send.frame.height))
        XCTAssertFalse(behind.isEmpty, "message=\(body.frame), input=\(draft.frame)")
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "Message passing behind floating composer"
        image.lifetime = .keepAlways
        add(image)
        list.swipeUp()
        waitForTailAbove(send, inset: 4)
        draft.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        draft.typeText("first line\nsecond line\nthird line\nfourth line")
        waitForTailAbove(draft, inset: 15)
        let bottom = XCTAttachment(screenshot: app.screenshot())
        bottom.name = "Last message above expanded composer"
        bottom.lifetime = .keepAlways
        add(bottom)
    }

    @MainActor
    func testMultilineComposerGrowsUpwardAndKeepsActionsReachable() {
        XCUIDevice.shared.orientation = .portrait
        let app = launch("chat")
        let draft = app.textFields["v2.message.draft"]
        let options = app.buttons["v2.message.composer.options"]
        let send = app.buttons["v2.message.send"]
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        XCTAssertFalse(send.isEnabled)
        draft.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let singleLineHeight = draft.frame.height
        let bottom = send.frame.maxY
        let message = "I checked the attachment and the earlier replies. I will send the updated notes here after the meeting."
        draft.typeText(message)
        XCTAssertGreaterThan(draft.frame.height, singleLineHeight + 10)
        XCTAssertTrue(send.isEnabled)
        let frames = "window=\(app.frame) keyboard=\(app.keyboards.firstMatch.frame) draft=\(draft.frame) options=\(options.frame) send=\(send.frame)"
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "Multiline composer with keyboard"
        image.lifetime = .keepAlways
        add(image)
        for action in [options, send] {
            XCTAssertTrue(action.isHittable, frames)
            XCTAssertGreaterThanOrEqual(action.frame.width, 44)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            XCTAssertEqual(action.frame.maxY, bottom, accuracy: 2)
        }
        let extraLines = "\n1\n2\n3\n4\n5\n6"
        draft.typeText(extraLines)
        let fullHeight = draft.frame.height
        draft.typeText("\n7\n8")
        XCTAssertEqual(draft.frame.height, fullHeight, accuracy: 1)
        options.tap()
        app.buttons["v2.message.mentions.toggle"].tap()
        XCTAssertTrue(app.textFields["v2.message.mentions"].waitForExistence(timeout: 5))
        XCTAssertEqual(draft.value as? String, message + extraLines + "\n7\n8")
    }

    @MainActor
    func testRotationPreservesDraftAndSettingsNavigation() {
        let device = XCUIDevice.shared
        device.orientation = .portrait
        defer { device.orientation = .portrait }
        let app = launch()
        let room = app.buttons["v2.conversation.group.00000000-0000-0000-0000-000000000101"]
        XCTAssertTrue(room.waitForExistence(timeout: 10)); room.tap()
        let draft = app.textFields["v2.message.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        let text = "iPad rotation draft"
        draft.tap(); draft.typeText(text)

        device.orientation = .landscapeLeft
        let landscape = NSPredicate { _, _ in app.frame.width > app.frame.height }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: landscape, object: nil)], timeout: 10), .completed)
        XCTAssertEqual(draft.value as? String, text)
        let tools = app.buttons["v2.conversation.detail.tools"]
        for element in [draft, app.buttons["v2.message.send"], app.buttons["v2.message.composer.options"], tools] {
            XCTAssertTrue(element.isHittable)
            XCTAssertFalse(element.frame.isEmpty)
            XCTAssertTrue(app.frame.contains(element.frame), "Control \(element.identifier) must fit the rotated window")
        }
        // Capture the screen directly; app-scoped cropping can use stale rotation coordinates.
        let landscapeScreen = XCUIScreen.main.screenshot()
        let landscapeImage = XCTAttachment(screenshot: landscapeScreen)
        landscapeImage.name = "Landscape draft before settings"
        landscapeImage.lifetime = .keepAlways
        add(landscapeImage)
        let landscapeFrames = XCTAttachment(string:
            "window=\(app.frame)\ndraft=\(draft.frame)\ntools=\(tools.frame)\nscreenImage=\(landscapeScreen.image.size)\nimageOrientation=\(landscapeScreen.image.imageOrientation.rawValue)")
        landscapeFrames.name = "Landscape layout frames"
        landscapeFrames.lifetime = .keepAlways
        add(landscapeFrames)

        tools.tap()
        let settings = app.navigationBars["群聊设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        device.orientation = .portrait
        let portrait = NSPredicate { _, _ in app.frame.height > app.frame.width }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: portrait, object: nil)], timeout: 10), .completed)
        settings.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        XCTAssertEqual(draft.value as? String, text)
        XCTAssertTrue(draft.isHittable)
        XCTAssertTrue(app.frame.contains(draft.frame))
        let portraitImage = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        portraitImage.name = "Portrait draft after settings"
        portraitImage.lifetime = .keepAlways
        add(portraitImage)
    }

    @MainActor
    func testConsecutiveSendsCaptureTimelinePositions() {
        let app = launch("chat")
        let draft = app.textFields["v2.message.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        draft.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        for index in 1...3 {
            app.typeText("Scroll regression message \(index)")
            app.buttons["v2.message.send"].tap()
            let completed = NSPredicate { _, _ in
                let send = app.buttons["v2.message.send"]
                return send.exists && !send.isEnabled
                    && app.staticTexts["v2.message.send-feedback"].exists
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: completed, object: nil)], timeout: 10), .completed)
            XCTAssertTrue(app.keyboards.firstMatch.exists, "Sending must retain keyboard focus for the next message")
            XCTAssertTrue(app.staticTexts["Scroll regression message \(index)"].isHittable)
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Timeline after send \(index)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        // Touch the transparent gap just above the glass. It belongs to the timeline,
        // even though it lies within the composer's outer layout padding.
        let send = app.buttons["v2.message.send"]
        let point = CGPoint(x: draft.frame.midX, y: send.frame.minY - 7)
        XCTAssertTrue(app.scrollViews["v2.message.list"].frame.contains(point))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "Tapping the chat outside the composer still dismisses the keyboard")
    }

    @MainActor
    func testIncomingMessagesFollowLatestWithoutSending() {
        let app = XCUIApplication()
        app.launchArguments = ["-v2-mock-preview", "-v2-mock-hide-controls", "-v2-mock-screen", "chat", "-v2-mock-incoming-controls"]
        app.launch()
        XCTAssertTrue(app.textFields["v2.message.draft"].waitForExistence(timeout: 10))
        let receive = app.buttons["mock.receive-messages"]
        XCTAssertTrue(receive.waitForExistence(timeout: 5))
        receive.tap()
        let tail = app.staticTexts["实时接收测试消息 17"]
        XCTAssertTrue(tail.waitForExistence(timeout: 5))
        XCTAssertTrue(tail.isHittable)
        let received = XCTAttachment(screenshot: app.screenshot())
        received.name = "Incoming messages at latest end"
        received.lifetime = .keepAlways
        add(received)
        let list = app.descendants(matching: .any)["v2.message.list"].firstMatch
        XCTAssertTrue(list.exists)
        list.swipeDown()
        receive.tap()
        let latest = app.staticTexts["实时接收测试消息 29"]
        XCTAssertFalse(latest.exists && latest.isHittable)
        for _ in 0..<5 {
            if latest.exists && latest.isHittable { break }
            list.swipeUp()
        }
        XCTAssertTrue(latest.exists && latest.isHittable)
        let history = XCTAttachment(screenshot: app.screenshot())
        history.name = "Incoming messages preserve history viewport"
        history.lifetime = .keepAlways
        add(history)
    }

    @MainActor
    func testFocusedHistoryOpensOnTheRequestedMessage() {
        let app = launch("chat", extraArguments: ["-v2-mock-paged-history", "-v2-mock-focused-history"])
        let target = app.descendants(matching: .any)["v2.message.body.history-24"].firstMatch
        let draft = app.textFields["v2.message.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        let midpoint = (app.navigationBars.firstMatch.frame.maxY + draft.frame.minY) / 2
        let centered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            target.exists && target.isHittable && abs(target.frame.midY - midpoint) < 70
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [centered], timeout: 6), .completed,
                       "target center=\(target.exists ? target.frame.midY : -1), viewport center=\(midpoint)")
    }

    @MainActor
    func testOlderPageKeepsVisibleMessageAtSameHeight() {
        let app = launch("chat", extraArguments: ["-v2-mock-paged-history"])
        let list = app.scrollViews["v2.message.list"]
        let anchor = app.descendants(matching: .any)["v2.message.body.history-22"].firstMatch
        let tail = app.descendants(matching: .any)["v2.message.body.history-30"].firstMatch
        XCTAssertTrue(tail.waitForExistence(timeout: 10))
        XCTAssertTrue(tail.isHittable)
        list.swipeDown(velocity: .fast)
        let older = app.buttons["v2.message.load-older"]
        let loading = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            older.exists && !older.isEnabled && anchor.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loading], timeout: 5), .completed)
        let y = anchor.frame.minY
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !older.exists || !older.isHittable || older.isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 8), .completed)
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            anchor.exists && anchor.isHittable && abs(anchor.frame.minY - y) <= 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 4), .completed,
                       "anchor before=\(y) after=\(anchor.exists ? anchor.frame.minY : -1)")
        let after = anchor.frame.minY
        print("History prepend · before \(y) pt · after \(after) pt")
        XCTAssertEqual(after, y, accuracy: 1)
        let earlier = app.descendants(matching: .any)["v2.message.body.history-12"].firstMatch
        for _ in 0..<3 {
            if earlier.exists && earlier.isHittable { break }
            list.swipeDown(velocity: .fast)
        }
        XCTAssertTrue(earlier.exists && earlier.isHittable)
    }

    @MainActor
    func testCachedContactCanOpenChatWithoutRelationshipRefresh() {
        // The preview source deliberately has no remote social-baseline service.
        let app = launch("contacts")
        let contact = app.buttons["v2.contacts.friend.00000000-0000-0000-0000-000000000201"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
        let message = app.buttons["v2.user.message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertTrue(message.isEnabled)
        let profile = XCTAttachment(screenshot: app.screenshot())
        profile.name = "Profile hierarchy with primary message action"
        profile.lifetime = .keepAlways
        add(profile)
        message.tap()
        XCTAssertTrue(app.textFields["v2.message.draft"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["v2.user.message"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Contact opened chat from local identity"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testAccountHierarchyKeepsSettingsReachable() {
        let app = launch("me")
        let privacy = app.buttons["v2.privacy.open"]
        XCTAssertTrue(privacy.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["v2.message.favorites"].exists)
        XCTAssertTrue(app.buttons["v2.sign-out"].exists)
        XCTAssertFalse(app.buttons["v2.resources.open"].exists)
        let account = XCTAttachment(screenshot: app.screenshot())
        account.name = "Account grouped settings hierarchy"
        account.lifetime = .keepAlways
        add(account)
        privacy.tap()
        XCTAssertTrue(app.switches["v2.privacy.allow-stranger-messages"].waitForExistence(timeout: 5))
        app.buttons["v2.privacy.done"].tap()
        XCTAssertTrue(privacy.waitForExistence(timeout: 5))
    }

    @MainActor
    func testHostedMessageAuthorCanPresentAndDismissProfile() {
        let app = launch("chat")
        let author = app.buttons["v2.message.author-profile.mock-message-1"]
        XCTAssertTrue(author.waitForExistence(timeout: 15)); author.tap()
        let profile = app.navigationBars["用户资料"]
        XCTAssertTrue(profile.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["小林"].waitForExistence(timeout: 5))
        let shown = XCTAttachment(screenshot: app.screenshot())
        shown.name = "Hosted message author profile sheet"; shown.lifetime = .keepAlways; add(shown)
        profile.buttons["关闭"].tap()
        XCTAssertTrue(profile.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.textFields["v2.message.draft"].exists)
        XCTAssertTrue(author.exists)
    }

    @MainActor
    func testSystemPhotoSelectionPersistsAndRemovalSurvivesRelaunch() {
        let app = XCUIApplication(), scope = UUID().uuidString
        app.launchArguments = ["-v2-mock-preview", "-v2-mock-hide-controls", "-v2-mock-screen", "chat",
            "-v2-mock-resource-staging-scope", scope, "-AppleLanguages", "(zh-Hans)"]
        app.launch()
        let draft = app.textFields["v2.message.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 15)); draft.tap(); draft.typeText("photo selection draft")
        app.buttons["v2.message.composer.options"].tap()
        app.buttons["v2.message.photo.add"].tap()
        let cell = app.scrollViews["photosView_content_scroll_view"].images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "System photo picker asset hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        cell.tap()
        let confirm = app.navigationBars["照片"].buttons["完成"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5)); XCTAssertTrue(confirm.isEnabled); confirm.tap()
        let remove = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "v2.message.attachment.remove.")).firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ AND value == %@", "附件 ", "已添加，发送时上传")).firstMatch.exists)
        XCTAssertEqual(draft.value as? String, "photo selection draft")
        let selected = XCTAttachment(screenshot: app.screenshot())
        selected.name = "System selected photo becomes a managed chat attachment"; selected.lifetime = .keepAlways; add(selected)
        app.terminate(); app.launch()
        XCTAssertTrue(remove.waitForExistence(timeout: 20))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "v2.message.attachment.remove.")).count, 1)
        let restoredPixels = NSPredicate { _, _ in Self.containsImportedPhotoPreview(app.screenshot()) }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: restoredPixels, object: nil)], timeout: 10), .completed)
        let restored = XCTAttachment(screenshot: app.screenshot())
        restored.name = "Reopened draft renders original photo bytes"; restored.lifetime = .keepAlways; add(restored)
        remove.tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 10))
        app.terminate(); app.launch()
        XCTAssertTrue(draft.waitForExistence(timeout: 15))
        // Timeline publication follows durable attachment restoration. Waiting
        // for real messages avoids accepting a transient empty composer.
        XCTAssertTrue(app.staticTexts["好的，下午三点一起讨论～"].waitForExistence(timeout: 15))
        XCTAssertFalse(remove.exists)
        let removed = XCTAttachment(screenshot: app.screenshot())
        removed.name = "Removed attachment stays absent after restored timeline"; removed.lifetime = .keepAlways; add(removed)
        app.terminate(); app.launchArguments += ["-v2-mock-resource-staging-cleanup"]; app.launch()
        XCTAssertTrue(app.staticTexts["附件测试数据已清理"].waitForExistence(timeout: 10)); app.terminate()
    }

    private static func containsImportedPhotoPreview(_ screenshot: XCUIScreenshot) -> Bool {
        guard let image = UIImage(data: screenshot.pngRepresentation)?.cgImage else { return false }
        let width = 64, height = 128
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        return pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let bytes = buffer.bindMemory(to: UInt8.self)
            var blue = 0
            for offset in stride(from: 0, to: bytes.count, by: 4) {
                if bytes[offset] < 80 && bytes[offset + 1] > 60 && bytes[offset + 1] < 180 && bytes[offset + 2] > 170 { blue += 1 }
            }
            // The seeded photo's blue 48pt preview is the only blue payload
            // in this neutral chat fixture. A name/icon alone cannot pass.
            return blue > width * height / 500
        }
    }

    @MainActor
    func testChatPhotoPickerCanOpenAndCancelWithoutLosingDraft() {
        let app = launch("chat")
        let draft = app.textFields["v2.message.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        draft.tap()
        draft.typeText("photo draft")
        app.buttons["v2.message.composer.options"].tap()
        let photos = app.buttons["v2.message.photo.add"]
        XCTAssertTrue(photos.waitForExistence(timeout: 5))
        photos.tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        let loading = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "正在加载", "Loading")).firstMatch
        XCTAssertTrue(loading.waitForNonExistence(timeout: 20))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "System photo library picker"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        cancel.tap()
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        XCTAssertEqual(draft.value as? String, "photo draft")
        XCTAssertFalse(app.otherElements["v2.message.attachments"].exists)
    }

    @MainActor
    func testNativeTabsPrivacyAndChatMenusRemainReachable() {
        let app = launch()
        let contactsTab = tabItems("联系人", in: app).firstMatch
        XCTAssertTrue(contactsTab.waitForExistence(timeout: 10))
        contactsTab.tap()
        XCTAssertTrue(app.staticTexts["小林"].waitForExistence(timeout: 10))
        tabItems("我的", in: app).firstMatch.tap()
        app.buttons["v2.privacy.open"].tap()
        XCTAssertTrue(app.switches["v2.privacy.allow-stranger-messages"].waitForExistence(timeout: 10))
        app.buttons["v2.privacy.done"].tap()
        tabItems("消息", in: app).firstMatch.tap()
        app.buttons["v2.conversation.tools"].tap()
        // The native menu preserves action labels, but not SwiftUI identifiers.
        let newGroup = app.buttons["新建群聊"]
        XCTAssertTrue(newGroup.waitForExistence(timeout: 5)); newGroup.tap()
        let groupTitle = app.textFields["v2.conversation.group-title"]
        XCTAssertTrue(groupTitle.waitForExistence(timeout: 5))
        app.buttons["v2.conversation.group-cancel"].tap()
        XCTAssertTrue(groupTitle.waitForNonExistence(timeout: 5))
        app.terminate()
        app.launchArguments = ["-v2-mock-preview", "-v2-mock-hide-controls", "-v2-mock-screen", "chat"]
        app.launch()
        XCTAssertTrue(app.textFields["v2.message.draft"].waitForExistence(timeout: 10))
        app.buttons["v2.message.composer.options"].tap()
        XCTAssertTrue(app.buttons["文件"].waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Native composer menu"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
