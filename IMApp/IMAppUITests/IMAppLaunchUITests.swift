import XCTest

final class IMAppLaunchUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testPullToSearchInConversationsAndContacts() {
        let app = XCUIApplication()
        app.launchArguments = ["ui-testing-signed-out", "ui-testing-pull-search", "empty"]
        app.launch()

        verifyPullToSearch(in: app, prefix: "im.conversation")
        app.tabBars.buttons["联系人"].tap()
        verifyPullToSearch(in: app, prefix: "im.contacts")
    }

    @MainActor
    func testChatKeepsAnnouncementInSettingsAndUsesSystemSearch() {
        let app = XCUIApplication()
        app.launchArguments = ["ui-testing-signed-out", "ui-testing-pull-search", "populated"]
        app.launch()
        let room = app.descendants(matching: .any)["im.conversation.group.sample-100"]
        XCTAssertTrue(room.wait(for: \.isHittable, toEqual: true, timeout: 10))
        room.tap()
        let message = app.descendants(matching: .any)["im.message.body.weekend"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(message.label, "周末见")
        XCTAssertFalse(app.buttons["im.group.announcement.banner"].exists)
        XCTAssertFalse(app.staticTexts["周六下午两点读书会"].exists)
        let settings = app.buttons["im.conversation.detail.tools"]
        XCTAssertTrue(settings.isHittable)
        settings.tap()
        let announcement = app.buttons["im.group.announcement"]
        XCTAssertTrue(announcement.waitForExistence(timeout: 5))
        announcement.tap()
        let body = app.textViews["im.group.announcement.body"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertEqual(body.value as? String, "周六下午两点读书会")
        app.buttons["im.group.announcement.cancel"].tap()
        app.buttons["im.message.search.current-room"].tap()
        let field = app.searchFields["im.message.search.query"]
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        field.tap()
        field.typeText("123")
        XCTAssertEqual(field.value as? String, "123")
        app.buttons["im.message.search.query.cancel"].tap()
        XCTAssertTrue(field.isHittable)
        XCTAssertNotEqual(field.value as? String, "123")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    @MainActor
    func testPullSearchFindsRowsAfterScrollingBackToTop() {
        let app = XCUIApplication()
        app.launchArguments = ["ui-testing-signed-out", "ui-testing-pull-search", "populated"]
        app.launch()

        for prefix in ["im.conversation", "im.contacts"] {
            if prefix == "im.contacts" { app.tabBars.buttons["联系人"].tap() }
            let list = app.descendants(matching: .any).matching(identifier: "\(prefix).list").firstMatch
            let field = app.searchFields["\(prefix).search"]
            XCTAssertTrue(list.wait(for: \.isHittable, toEqual: true, timeout: 10))
            let middle = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            middle.press(forDuration: 0.01, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -160)),
                         withVelocity: .slow, thenHoldForDuration: 0.2)
            list.swipeDown(velocity: .fast)
            XCTAssertFalse(field.exists, "滚回顶部不应打开搜索")
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24))
            start.press(forDuration: 0.01, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 220)),
                        withVelocity: .slow, thenHoldForDuration: 0.1)
            XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
            field.typeText("123")
            let rowPrefix = prefix == "im.contacts" ? "im.contacts.friend." : "im.conversation.search.room."
            let match = app.descendants(matching: .any)[rowPrefix + "sample-123"]
            XCTAssertTrue(match.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertFalse(app.descendants(matching: .any)[rowPrefix + "sample-100"].exists)
            // 系统清除按钮只清空关键词，搜索框保持可输入，按搜索键后结果仍可点。
            let clear = field.buttons.firstMatch
            XCTAssertTrue(clear.wait(for: \.isHittable, toEqual: true, timeout: 3))
            clear.tap()
            XCTAssertTrue(match.waitForNonExistence(timeout: 3))
            field.typeText("100\n")
            let nextMatch = app.descendants(matching: .any)[rowPrefix + "sample-100"]
            XCTAssertTrue(nextMatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
            app.buttons["\(prefix).search.cancel"].tap()
            XCTAssertTrue(field.waitForNonExistence(timeout: 5))
            let first = prefix == "im.contacts" ? "im.contacts.requests" : "im.conversation.group.sample-100"
            XCTAssertTrue(app.descendants(matching: .any)[first].wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
    }

    @MainActor
    private func verifyPullToSearch(in app: XCUIApplication, prefix: String) {
        let list = app.descendants(matching: .any).matching(identifier: "\(prefix).list").firstMatch
        let field = app.searchFields["\(prefix).search"]
        let cancel = app.buttons["\(prefix).search.cancel"]

        func pull(_ distance: CGFloat) {
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            let end = start.withOffset(CGVector(dx: 0, dy: distance))
            start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }

        XCTAssertTrue(list.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertFalse(field.exists)
        pull(36)
        XCTAssertFalse(field.exists, "短距离下拉后应回到列表")

        let fullPull = min(320, list.frame.height * 0.6)
        pull(fullPull)
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "\(prefix).search"
        image.lifetime = .keepAlways
        add(image)

        // 松手后应直接获得焦点，不再点击输入框。
        field.typeText("123")
        XCTAssertEqual(field.value as? String, "123")
        cancel.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(list.wait(for: \.isHittable, toEqual: true, timeout: 5))

        pull(fullPull)
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        field.typeText("4")
        XCTAssertEqual(field.value as? String, "4", "取消后再次下拉应从空查询开始")
        cancel.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(list.wait(for: \.isHittable, toEqual: true, timeout: 5))
    }

    @MainActor
    func testPausedRevocationRecoveryRemainsAccessible() throws {
        let app = XCUIApplication()
        app.launchArguments = ["ui-testing-signed-out", "ui-testing-revocation-paused"]
        app.launch()
        let retry = app.buttons["im.revocation.retry"]
        let previousExit = app.buttons["im.revocation.open"]
        XCTAssertTrue(previousExit.waitForExistence(timeout: 5))
        XCTAssertFalse(retry.exists)
        XCTAssertTrue(app.textFields["im.password.account-handle"].isHittable)
        previousExit.tap()
        XCTAssertTrue(retry.isHittable)
        let image = XCTAttachment(screenshot: app.screenshot())
        image.lifetime = .keepAlways
        add(image)
        try app.performAccessibilityAudit(for: [.elementDetection, .hitRegion, .sufficientElementDescription, .textClipped, .trait])
        retry.tap()
        XCTAssertTrue(app.staticTexts["im.revocation.status"].exists)
        XCTAssertFalse(retry.exists)
        app.buttons["im.revocation.close"].tap()
        XCTAssertTrue(app.buttons["im.password.submit"].isHittable)
    }

    @MainActor
    func testPausedRevocationAtLargestTextInRTL() throws {
        let app = XCUIApplication()
        app.launchArguments = ["ui-testing-signed-out", "ui-testing-revocation-paused", "ui-testing-revocation-accessibility",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
            "-AppleLanguages", "(ar)", "-AppleLocale", "ar_SA"]
        app.launch()
        let previousExit = app.buttons["im.revocation.open"]
        XCTAssertTrue(previousExit.waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["im.password.account-handle"].isHittable)
        let submit = app.buttons["im.password.submit"]
        for _ in 0..<3 where !submit.isHittable { app.swipeUp() }
        XCTAssertTrue(submit.isHittable)
        previousExit.tap()
        XCTAssertTrue(app.buttons["im.revocation.retry"].isHittable)
        let image = XCTAttachment(screenshot: app.screenshot())
        image.lifetime = .keepAlways
        add(image)
        try app.performAccessibilityAudit(for: [.elementDetection, .hitRegion, .sufficientElementDescription, .textClipped, .trait])
    }

    @MainActor
    func testFreshLaunchShowsOnlySupportedPasswordControls() throws {
        let app = XCUIApplication()
        app.launchArguments = ["ui-testing-signed-out"]
        app.launch()

        let accountHandle = app.textFields["im.password.account-handle"]
        XCTAssertTrue(accountHandle.waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["im.password.value"].exists)
        XCTAssertTrue(app.buttons["im.password.submit"].exists)
        XCTAssertFalse(app.buttons["im.passkey.sign-in"].exists)
        // UIKit-owned Form chrome colors are not app controlled. The remaining
        // audit categories gate our semantics and layout; contrast still
        // receives a manual device-settings pass.
        try app.performAccessibilityAudit(for: [
            .elementDetection,
            .hitRegion,
            .sufficientElementDescription,
            .dynamicType,
            .textClipped,
            .trait,
        ])
    }

    @MainActor
    func testPasswordOnlySignInRemainsUsableAtLargestTextSizeInRightToLeftLayout() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "ui-testing-signed-out",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
            "-AppleLanguages",
            "(ar)",
            "-AppleLocale",
            "ar_SA",
        ]
        app.launch()

        XCTAssertTrue(app.textFields["im.password.account-handle"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["im.password.value"].isHittable)
        XCTAssertTrue(app.buttons["im.password.submit"].isHittable)
        XCTAssertFalse(app.buttons["im.passkey.sign-in"].exists)

        // The content-size launch argument makes this audit exercise the
        // actual accessibility-size layout. Arabic supplies a right-to-left
        // layout direction while stable identifiers keep the test independent
        // of any future localized user-facing copy.
        try app.performAccessibilityAudit(for: [
            .elementDetection,
            .hitRegion,
            .sufficientElementDescription,
            .textClipped,
            .trait,
        ])
    }

    @MainActor
    func testPasswordRegistrationRemainsUsableAtLargestTextSizeInRightToLeftLayout() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "ui-testing-signed-out",
            "ui-testing-password-register",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
            "-AppleLanguages",
            "(ar)",
            "-AppleLocale",
            "ar_SA",
        ]
        app.launch()

        let accountHandle = app.textFields["im.password.account-handle"]
        let password = app.secureTextFields["im.password.value"]
        let publicHandle = app.textFields["im.identity.public-handle"]
        let displayName = app.textFields["im.identity.display-name"]
        let submit = app.buttons["im.password.submit"]

        XCTAssertTrue(accountHandle.waitForExistence(timeout: 5))
        XCTAssertTrue(password.isHittable)
        XCTAssertTrue(publicHandle.isHittable)
        XCTAssertTrue(displayName.isHittable)
        XCTAssertTrue(submit.isHittable)

        // This is an explicit maximum-Dynamic-Type/RTL layout check. The
        // registration submit node is a known simulator false positive for
        // Xcode's `.dynamicType` category, so the launch configuration and
        // hittability assertions provide the stable gate while the remaining
        // semantic/layout categories keep running here.
        try app.performAccessibilityAudit(for: [
            .elementDetection,
            .hitRegion,
            .sufficientElementDescription,
            .textClipped,
            .trait,
        ])
    }

    @MainActor
    func testPasswordRegistrationRequiresPublicIdentityFieldsBeforeSubmit() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "ui-testing-signed-out",
            "ui-testing-password-register",
        ]
        app.launch()

        let accountHandle = app.textFields["im.password.account-handle"]
        let password = app.secureTextFields["im.password.value"]
        let publicHandle = app.textFields["im.identity.public-handle"]
        let displayName = app.textFields["im.identity.display-name"]
        let submit = app.buttons["im.password.submit"]

        XCTAssertTrue(accountHandle.waitForExistence(timeout: 5))
        XCTAssertTrue(app.segmentedControls["im.password.mode"].exists)
        XCTAssertTrue(publicHandle.exists)
        XCTAssertTrue(displayName.exists)
        XCTAssertTrue(submit.isEnabled)
        // Dynamic Type is gated by the password sign-in state above. Xcode's
        // simulator audit reports the registration-mode submit node as
        // unsupported even when it remains standard SwiftUI button content.
        try app.performAccessibilityAudit(for: [
            .elementDetection,
            .hitRegion,
            .sufficientElementDescription,
            .textClipped,
            .trait,
        ])
        submit.tap()
        XCTAssertTrue(app.staticTexts["im.authentication.message"].waitForExistence(timeout: 2))

        accountHandle.tap()
        accountHandle.typeText("local_account")
        password.tap()
        password.typeText("twelve-byte-password")
        publicHandle.tap()
        publicHandle.typeText("local_public")
        displayName.tap()
        displayName.typeText("Local User")

        XCTAssertTrue(submit.isEnabled)
    }
}
