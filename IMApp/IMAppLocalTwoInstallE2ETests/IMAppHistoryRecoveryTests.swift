import XCTest

/// Run with an ordinary QA account containing a direct conversation with more
/// than one local timeline page. Credentials belong only in the test runner.
final class IMAppHistoryRecoveryTests: XCTestCase {
    @MainActor func testReopeningCachedHistoryShowsMessageBodies() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard let handle = env["HISTORY_TEST_LOGIN"], let password = env["HISTORY_TEST_PASSWORD"] else {
            throw XCTSkip("需要指定有历史消息的集成测试账号")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let submit = app.buttons["v2.password.submit"]
        if submit.waitForExistence(timeout: 3) {
            let login = app.textFields["v2.password.account-handle"]
            login.tap(); login.typeText(handle)
            let field = app.secureTextFields["v2.password.value"]
            field.tap(); field.typeText(password)
            submit.tap()
        }
        let chats = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "v2.conversation.direct."))
        XCTAssertTrue(chats.firstMatch.waitForExistence(timeout: 60))
        let requestedPrefix = env["HISTORY_TEST_CHAT_PREFIX"]
        let chat = requestedPrefix.map { prefix in
            chats.matching(NSPredicate(format: "label BEGINSWITH[c] %@", prefix)).firstMatch
        } ?? chats.firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 30))
        let row = app.buttons[chat.identifier]
        let body = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "v2.message.body.")).firstMatch
        // Allow the first network-backed page to arrive. Subsequent entries
        // must display the already cached page even while other rooms catch up.
        row.tap()
        XCTAssertTrue(body.waitForExistence(timeout: 45))
        // The pagination header lives above the viewport. Assert the visible
        // message on each entry without scrolling away from the latest page.
        for _ in 0..<3 {
            app.navigationBars.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.tap()
            XCTAssertTrue(body.waitForExistence(timeout: 5), "重进已缓存的会话后应能看到真实消息正文")
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let connected = app.buttons["v2.connection-status"]
        let ready = expectation(for: NSPredicate(format: "value == %@", "已连接"), evaluatedWith: connected)
        wait(for: [ready], timeout: 10)
    }
}
