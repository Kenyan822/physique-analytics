import XCTest

/// 食事の写真をエージェントに渡す流れ（要件 N-06 / ADR-0019）。**押せるか・届くか**だけを見る。
///
/// 送る中身（JPEG・店名だけ・時刻）と、取り直しの止め方は `swift test` が見ている。
/// カメラとライブラリはシステムの UI なので、テスト用の写真で代える。
final class MealDraftTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launch()
    }

    /// 撮る口から送るまで。**一言を打っている最中も「送る」が押せること**（#202 と同じ事故）
    func test_写真を撮って一言を添えて送れる() {
        let open = app.buttons["newMealDraft"]
        XCTAssertTrue(open.waitForExistence(timeout: UITimeout.slow), "撮る口が出ること")
        XCTAssertTrue(open.isHittable, "押せる位置にあること")
        open.tap()

        let stub = app.buttons["draftStubPhoto"]
        XCTAssertTrue(stub.waitForExistence(timeout: UITimeout.normal), "テスト用の写真の口が出ること")
        stub.tap()
        // 1枚目を足すとサムネイルの行が現れてレイアウトが動く。止まってから押す
        waitUntilHittable(stub)
        stub.tap()

        // **聞いていなければ誘う。** 押したら権限を聞いて店名が出る
        let places = app.buttons["enableDraftPlaces"]
        XCTAssertTrue(places.waitForExistence(timeout: UITimeout.normal), "店の候補を誘うこと")
        // 写真を足した直後はレイアウトが動いていて、押しても届かないことがある
        waitUntilHittable(places)
        places.tap()
        XCTAssertTrue(app.staticTexts["draftPlaces"].waitForExistence(timeout: UITimeout.normal), "店名が出ること")

        let note = app.textFields["draftNote"]
        XCTAssertTrue(note.isHittable, "一言を打てる位置にあること")
        note.tap()
        note.typeText("ご飯大盛り")

        let send = app.buttons["sendMealDraft"]
        XCTAssertTrue(send.isHittable, "キーボードが出ていても送れること")
        send.tap()

        XCTAssertFalse(
            app.buttons["sendMealDraft"].waitForExistence(timeout: 3),
            "送ったら閉じること"
        )
    }

    /// #402。**写真を足さずに、一言だけで送れること**
    func test_写真なしで一言だけを送れる() {
        let open = app.buttons["newMealDraft"]
        XCTAssertTrue(open.waitForExistence(timeout: UITimeout.slow), "撮る口が出ること")
        open.tap()

        let send = app.buttons["sendMealDraft"]
        XCTAssertTrue(send.waitForExistence(timeout: UITimeout.normal), "送るが出ること")
        XCTAssertFalse(send.isEnabled, "写真も一言も無ければ押せないこと")

        let note = app.textFields["draftNote"]
        XCTAssertTrue(note.isHittable, "一言を打てる位置にあること")
        note.tap()
        note.typeText("吉野家のチゲ鍋定食")

        XCTAssertTrue(send.isHittable, "キーボードが出ていても押せること")
        XCTAssertTrue(send.isEnabled, "一言だけで押せること")
        send.tap()

        XCTAssertFalse(
            app.buttons["sendMealDraft"].waitForExistence(timeout: 3),
            "送ったら閉じること"
        )
    }

    /// 一覧から提案を開き、直して記録する。**数字を直している最中も「記録する」が押せること**
    func test_確認待ちの提案を直して記録できる() {
        openList()

        let row = app.buttons["mealDraftRow.proposed"]
        XCTAssertTrue(row.waitForExistence(timeout: UITimeout.normal), "提案の行が出ること")
        XCTAssertTrue(row.isHittable, "押せる位置にあること")
        row.tap()

        let p = app.textFields["draftItemP"]
        XCTAssertTrue(p.waitForExistence(timeout: UITimeout.normal), "P の欄が出ること")
        XCTAssertTrue(p.isHittable, "直せる位置にあること")
        p.tap()
        p.typeText("5")

        let confirm = app.buttons["confirmDraft"]
        XCTAssertTrue(confirm.isHittable, "キーボードが出ていても記録できること")
        confirm.tap()

        // **消えるだけにしない。** 記録した日（写真の撮影日）を開いて一言出す。
        // スタブは今日の日付で記録する
        let notice = app.staticTexts["draftRecordedNotice"]
        XCTAssertTrue(notice.waitForExistence(timeout: UITimeout.normal), "記録した日が出ること")
        XCTAssertEqual(notice.label, "\(todayMonthDay()) の昼食に記録しました")
        XCTAssertFalse(app.buttons["confirmDraft"].exists, "確認待ちは閉じていること")
        let recorded = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "からあげ定食")).firstMatch
        XCTAssertTrue(recorded.waitForExistence(timeout: UITimeout.normal),
                      "記録した食事が食事の画面に出ること")
    }

    /// 文章で直す。**送ったら「推定中」が出ること**
    func test_提案を文章で直せる() {
        openList()
        app.buttons["mealDraftRow.proposed"].tap()

        // 質問の欄の分だけ下にある。Form は画面外の行を作らないので、送ってから探す
        XCTAssertTrue(app.buttons["confirmDraft"].waitForExistence(timeout: UITimeout.normal), "提案が開くこと")
        let message = app.textFields["draftMessage"]
        scrollUntilHittable(message)
        XCTAssertTrue(message.exists, "修正の欄が出ること")
        message.tap()
        message.typeText("ご飯は並")

        let send = app.buttons["sendDraftMessage"]
        XCTAssertTrue(send.isHittable, "キーボードが出ていても送れること")
        send.tap()

        XCTAssertTrue(
            app.staticTexts["draftEstimating"].waitForExistence(timeout: UITimeout.normal),
            "推定中が出ること"
        )
    }

    /// 質問に答える。**選択肢も「答えて推定し直す」も押せること**
    func test_質問に選択肢で答えられる() {
        openList()
        app.buttons["mealDraftRow.proposed"].tap()

        let choice = app.buttons["draftChoice.0.2"]
        XCTAssertTrue(choice.waitForExistence(timeout: UITimeout.normal), "選択肢が出ること")
        XCTAssertTrue(choice.isHittable, "選択肢が押せる位置にあること")
        choice.tap()

        let send = app.buttons["sendAnswers"]
        XCTAssertTrue(send.isHittable, "答えて推定し直すが押せる位置にあること")
        XCTAssertTrue(send.isEnabled, "選んだら押せること")
        send.tap()

        XCTAssertTrue(app.descendants(matching: .any)["draftEstimating"].firstMatch
                          .waitForExistence(timeout: UITimeout.normal), "送ったら推定し直すこと")
    }

    /// 破棄する。**消すのは確かめてから**
    func test_提案を破棄できる() {
        openList()
        app.buttons["mealDraftRow.proposed"].tap()

        XCTAssertTrue(app.buttons["confirmDraft"].waitForExistence(timeout: UITimeout.normal), "提案が開くこと")
        let discard = app.buttons["discardDraft"]
        scrollUntilHittable(discard)
        XCTAssertTrue(discard.exists, "破棄が出ること")
        XCTAssertTrue(discard.isHittable, "押せる位置にあること")
        discard.tap()

        // **iOS 26 の confirmationDialog は同じボタンが2つ見つかる。** firstMatch で取る
        let sure = app.buttons["confirmDiscardDraft"].firstMatch
        XCTAssertTrue(sure.waitForExistence(timeout: UITimeout.normal), "確かめる口が出ること")
        sure.tap()

        XCTAssertFalse(
            app.buttons["mealDraftRow.proposed"].waitForExistence(timeout: 3),
            "破棄したら一覧から消えること"
        )
    }

    /// 推定に失敗したら手入力に回せる。**閉じたら P の欄に打てること**
    func test_失敗した下書きを手入力に回せる() {
        openList()

        let row = app.buttons["mealDraftRow.failed"]
        XCTAssertTrue(row.waitForExistence(timeout: UITimeout.normal), "失敗の行が出ること")
        row.tap()

        let manual = app.buttons["draftManual"]
        XCTAssertTrue(manual.waitForExistence(timeout: UITimeout.normal), "手入力の口が出ること")
        XCTAssertTrue(manual.isHittable, "押せる位置にあること")
        manual.tap()

        XCTAssertTrue(
            app.textFields["draftP"].waitForExistence(timeout: UITimeout.normal),
            "食事の入力に戻ること"
        )
        XCTAssertFalse(app.buttons["draftManual"].exists, "一覧は閉じていること")
    }

    // MARK: -

    /// 今日の `11/28`。**JST で数える**（スタブは JST の今日で記録する）
    private func todayMonthDay() -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let c = cal.dateComponents([.month, .day], from: Date())

        return "\(c.month!)/\(c.day!)"
    }

    private func openList() {
        let open = app.buttons["openMealDrafts"]
        XCTAssertTrue(open.waitForExistence(timeout: UITimeout.slow), "確認待ちの口が出ること")
        XCTAssertTrue(open.isHittable, "押せる位置にあること")
        open.tap()
    }

    /// アニメーションが終わって押せるようになるまで待つ
    private func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = UITimeout.normal) {
        let hittable = NSPredicate(format: "isHittable == true")
        let expectation = XCTNSPredicateExpectation(predicate: hittable, object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, "押せる状態になること")
    }

    /// Form の下の方にある要素まで送る
    private func scrollUntilHittable(_ element: XCUIElement, attempts: Int = 5) {
        var n = 0
        // 画面外の行はまだ無いことがある。exists を先に見る（無い要素の isHittable は落ちる）
        while !(element.exists && element.isHittable), n < attempts {
            app.swipeUp()
            n += 1
        }
    }
}
