import XCTest

/// 残りの PFC からの相談（要件 N-09）。**押せるか・届くか**だけを見る。
///
/// 送る中身と取り直しの止め方は `swift test` が見ている。
final class MealConsultTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launch()
    }

    /// 食事タブから開いて送るまで。**打っている最中も「送る」が押せること**（#202 と同じ事故）
    func test_相談を開いて送れる() {
        let open = app.buttons["openConsult"]
        XCTAssertTrue(open.waitForExistence(timeout: UITimeout.slow), "相談の口が出ること")
        XCTAssertTrue(open.isHittable, "押せる位置にあること")
        open.tap()

        let input = app.textFields["consultInput"]
        XCTAssertTrue(input.waitForExistence(timeout: UITimeout.normal), "入力欄が出ること")
        XCTAssertTrue(input.isHittable, "打てる位置にあること")
        input.tap()
        input.typeText("夜ご飯どうしよう")

        let send = app.buttons["sendConsult"]
        XCTAssertTrue(send.isHittable, "キーボードが出ていても送れること")
        send.tap()

        XCTAssertTrue(
            app.otherElements["consultThinking"].waitForExistence(timeout: UITimeout.normal)
                || app.staticTexts["考えています（1〜2 分。閉じても届いたら通知が来ます）"].exists,
            "返事を待っていると出ること"
        )
        XCTAssertTrue(app.staticTexts["夜ご飯どうしよう"].exists, "送った文が出ること")
    }
}
