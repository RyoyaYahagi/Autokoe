import XCTest

final class VoiceInkUITestsLaunchTests: XCTestCase {

    override class var runsForEachTargetApplicationUIConfiguration: Bool {
        true
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunch() throws {
        let app = XCUIApplication()
        app.launch()

        // 起動直後に異常終了していないことを確認した上でスクリーンショットを記録する。
        XCTAssertNotEqual(app.state, .notRunning, "VoiceInk should be running when capturing launch screenshot")

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Launch Screen"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
