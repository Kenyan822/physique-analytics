import XCTest

/// メモと設定の「押せるか」（#414）。
final class MemoTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launch()
    }

    func test_メモタブで書くと保存される() {
        let tab = app.tabBars.buttons["メモ"]
        XCTAssertTrue(tab.waitForExistence(timeout: UITimeout.slow), "メモタブが出ること")
        XCTAssertTrue(tab.isHittable, "タブバーに直接出ること（その他に入らない）")
        tab.tap()

        let editor = app.textViews["memoEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: UITimeout.normal), "書く場所が出ること")
        XCTAssertTrue(editor.isHittable, "押せる位置にあること")
        editor.tap()
        editor.typeText("ジム 火木土")

        // 1 秒止まると送られる
        let status = app.staticTexts["memoStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: UITimeout.normal), "保存の状態が出ること")
        let deadline = Date().addingTimeInterval(UITimeout.normal)
        while !status.label.hasPrefix("保存済み"), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTAssertTrue(status.label.hasPrefix("保存済み"), "保存されること: \(status.label)")
    }

    /// 設定はタブから外し、右上の歯車から開く
    func test_歯車から設定を開ける() {
        // 食事タブには置いていない（日付が押し出される）
        app.tabBars.buttons["メモ"].tap()
        let gear = app.buttons["openSettings"].firstMatch
        XCTAssertTrue(gear.waitForExistence(timeout: UITimeout.slow), "歯車が出ること")
        XCTAssertTrue(gear.isHittable, "押せる位置にあること")
        gear.tap()

        let logout = app.buttons["ログアウト"]
        XCTAssertTrue(logout.waitForExistence(timeout: UITimeout.normal), "設定が開くこと")
        app.buttons["閉じる"].tap()
        XCTAssertFalse(app.tabBars.buttons["設定"].exists, "設定のタブは無いこと")
    }
}
