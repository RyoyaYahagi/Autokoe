import XCTest

final class VoiceInkUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testAppLaunches() throws {
        let app = XCUIApplication()
        app.launch()

        // メニューバー常駐設定でも起動自体は成功するため、終了状態でないことを最小アサーションとする。
        let launched = app.wait(for: .runningForeground, timeout: 10) || app.state == .runningBackground
        XCTAssertTrue(launched, "VoiceInk should remain running after launch")
    }
}
