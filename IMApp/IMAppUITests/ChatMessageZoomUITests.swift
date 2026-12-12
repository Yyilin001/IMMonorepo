import XCTest

final class ChatMessageZoomUITests: XCTestCase {
    @MainActor
    func testZoomFromHostedMessages() throws {
        guard #available(iOS 18, *) else { throw XCTSkip("原生缩放转场需要 iOS 18") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["ui-testing-signed-out", "ui-testing-chat-message-zoom"]
        app.launch()
        let close = app.buttons["im.message.image.close"]

        func open(_ id: String) {
            let source = app.descendants(matching: .any)["im.zoom.\(id)"]
            XCTAssertTrue(source.wait(for: \.isHittable, toEqual: true, timeout: 8))
            source.tap()
            XCTAssertTrue(close.waitForExistence(timeout: 5))
        }

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.86))
        open("first")
        let nearby = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
        start.press(forDuration: 0.05, thenDragTo: nearby, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(close.isHittable)
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.doubleTap()
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))

        open("second")
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["im.zoom.history"].waitForExistence(timeout: 5))

        open("withdraw")
        XCTAssertTrue(close.waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["im.zoom.withdrawn"].waitForExistence(timeout: 5))

        open("first")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
    }
}
