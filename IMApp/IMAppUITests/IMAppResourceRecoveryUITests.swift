import XCTest

final class IMAppResourceRecoveryUITests: XCTestCase {
    @MainActor
    func testAvatarOutcomeRecoversWithoutAnAccountTaskOrManualConfirmation() throws {
        continueAfterFailure = false
        let app = XCUIApplication(), scope = UUID().uuidString
        let arguments = ["ui-testing-signed-out", "ui-testing-resource-scope", scope,
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchArguments = arguments
        addTeardownBlock { @MainActor () async throws -> Void in
            let cleanup = XCUIApplication()
            cleanup.terminate()
            cleanup.launchArguments = arguments + ["ui-testing-resource-cleanup"]
            cleanup.launch()
            XCTAssertTrue(cleanup.staticTexts["im.resource-test.cleaned"].waitForExistence(timeout: 10))
            cleanup.terminate()
        }
        app.launch()
        openAvatar(app)
        XCTAssertTrue(app.descendants(matching: .any)["im.group.avatar.updating"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["im.group.avatar.query"].exists)
        XCTAssertFalse(app.buttons["im.group.avatar.close"].exists)
        app.buttons["im.group.avatar.done"].tap()
        XCTAssertTrue(app.buttons["im.group.avatar.manage"].waitForExistence(timeout: 5))
        openAvatar(app)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["im.group.avatar.updating"].waitForExistence(timeout: 10))

        app.terminate()
        app.launchArguments = arguments + ["ui-testing-resource-resolve"]
        app.launch()
        openAvatar(app)
        XCTAssertTrue(app.buttons["im.group.avatar.retry-closed"].waitForExistence(timeout: 30))
        // Permission loss prevents a new mutation, while account recovery still
        // settles the original operation without any user action.
        XCTAssertFalse(app.buttons["im.group.avatar.retry-closed"].isEnabled)
        XCTAssertFalse(app.buttons["im.group.avatar.query"].exists)
        XCTAssertFalse(app.buttons["im.group.avatar.close"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Avatar outcome recovered automatically"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor private func openAvatar(_ app: XCUIApplication) {
        let avatar = app.buttons["im.group.avatar.manage"]
        XCTAssertTrue(avatar.waitForExistence(timeout: 10))
        XCTAssertTrue(avatar.isHittable)
        XCTAssertTrue(avatar.label.contains("头像测试群"))
        XCTAssertEqual(app.buttons.matching(identifier: "im.group.avatar.manage").count, 1)
        XCTAssertFalse(app.buttons["im.message.forward.begin"].exists)
        XCTAssertFalse(app.buttons["im.group.avatar.pending.open"].exists)
        XCTAssertFalse(app.staticTexts["待处理群头像"].exists)
        avatar.tap()
        XCTAssertTrue(app.buttons["im.group.avatar.library"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["im.group.avatar.choose-resource"].exists)
        XCTAssertFalse(app.buttons["im.group.avatar.choose"].exists)
        XCTAssertFalse(app.buttons["im.group.avatar.remove"].exists)
    }
}
