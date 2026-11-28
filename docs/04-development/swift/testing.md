# Swift Testing —— 何をどう検証しているか

93 件。すべて `swift test`（SPM）で走り、**Xcode もシミュレータも要らない**。
実行は 0.1 秒未満。

## XCTest ではなく Swift Testing

```swift
import Testing

@Suite("食事の区分")
struct MealSlotTests {
    @Test("時刻から区分を推測する")
    func suggests() {
        #expect(slot(hour: 7) == .breakfast)
    }
}
```

| | XCTest | Swift Testing |
|---|---|---|
| 型 | `class: XCTestCase` | **`struct` でよい** |
| 検証 | `XCTAssertEqual(a, b)` | `#expect(a == b)` |
| 名前 | メソッド名（英数字） | `@Test("日本語で書ける")` |
| 並列 | 既定は直列 | **既定で並列** |
| 失敗時 | 期待値と実際値 | **式を分解して表示** |

### `#expect` はマクロなので式が見える

```
Expectation failed: (slot(hour: 4) → .lunch) == .snack
```

`XCTAssertEqual` だと `("lunch") is not equal to ("snack")` としか出ない。
**`slot(hour: 4)` が何を返したか**まで出るので、デバッガを開かずに済む。

### `#require` は「これが無いなら先は無意味」

```swift
let url = try #require(t.requests.first?.url)
#expect(url.path == "/v1/exercises")
```

`#expect` は失敗しても続行するが、`#require` は throw してそのテストを止める。
`nil` のまま次を評価しても `nil` 起因の失敗が連鎖するだけなので、ここで切る。

XCTest の `XCTUnwrap` に相当する。

## 偽物を注入する

### `HTTPTransport`

```swift
/// 記録した URLRequest を返すだけの偽 transport。
/// 実 API に繋ぐとテストがネットワークと DB の状態に依存する。
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    private(set) var requests: [URLRequest] = []
    var responses: [(Data, Int)] = []
    var error: Error?

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if let error { throw error }

        let (data, status) = responses.count > 1 ? responses.removeFirst() : responses[0]
        ...
    }
}
```

**`requests` を溜めているのが肝。** 応答を差し替えるだけでなく、
**送った内容を検証できる**。

```swift
@Test("部位で絞ると日本語がエンコードされる")
func filterByMuscleGroup() async throws {
    _ = try await api.listExercises(muscleGroup: .chest)

    let url = try #require(t.requests.first?.url)
    #expect(url.query?.contains("%E8%83%B8") == true)
}
```

`responses.count > 1 ? removeFirst() : responses[0]` は、
**1つだけ入れたら何回呼んでも同じものを返す**という手抜き。
複数入れたら順に消費する。呼び出し回数に応じて変える必要があるテスト
（リトライなど）だけ複数入れる。

### `SessionStore` / `PendingStore` / `HealthSource`

同じ形で、すべて protocol + メモリ実装。

```swift
final class MemoryPendingStore: PendingStore, @unchecked Sendable {
    private var data: Data?
    func load() -> Data? { data }
    func save(_ data: Data) { self.data = data }
    func clear() { data = nil }
}
```

`HealthSource` は特に効く。

```swift
/// **インターフェースにしてあるのは、実機が無くても取り込みの判断を
/// テストできるようにするため。** HealthKit はシミュレータでは
/// データが空なので、本物では検証にならない。
protocol HealthSource: Sendable {
```

「歩数は合計、体重は最後の値」のような**畳み込みの判断**は
`HealthSync.toDaily` に切り出してあり、純粋関数としてテストできる。

## `@MainActor` なモデルのテスト

```swift
@Suite("食事の記録")
@MainActor
struct MealModelTests {
    @Test("読み込むと合計と残量が出る")
    func load() async {
        let model = MealModel(api: api, date: "2026-09-16")
        await model.load()

        #expect(model.totals.kcal == 800)
    }
}
```

**`@Suite` に `@MainActor` を付ける。** 付けないと
`MealModel` のプロパティに触れずコンパイルが通らない。

## 時刻を引数にする

```swift
init(api: APIClient, date: String = JST.dateString(), now: Date = Date()) {
    self.date = date
    self.slot = MealSlot.suggested(at: now)
}
```

`Date()` を内部で呼ぶと、**テストが実行時刻に依存する**。
既定引数にしておけば本番のコードは変わらず、テストだけ固定値を渡せる。

`AuthClient.signIn(email:password:now:)` も同じ形。

```swift
func signIn(email: String, password: String, now: Date = Date()) async throws -> Session
```

## 踏んだ罠

### タイムゾーン依存（#171）

```swift
// ❌ 端末のタイムゾーンで Date を作る
let date = Calendar(identifier: .gregorian).date(from: c)!
```

JST の手元では通り、**UTC で走る CI では9時間ずれて11件落ちた**。

```swift
/// **JST で組み立てる。** 素の `Calendar` は端末のタイムゾーンで Date を作るので、
/// UTC で走る CI だと9時間ずれて全ケースが落ちる。
private func slot(hour: Int) -> MealSlot {
    var c = DateComponents()
    c.year = 2026; c.month = 9; c.day = 16; c.hour = hour
    let date = JST.calendar.date(from: c)!

    return MealSlot.suggested(at: date)
}
```

確認は環境変数で。

```console
$ TZ=UTC swift test
$ TZ=Asia/Tokyo swift test
$ TZ=America/New_York swift test
```

**手元が JST だけなのは、テストの半分を実行していないのと同じ。**

同じ種類のバグが Web 側にもあった（#175）。そちらは SSR と
ブラウザでタイムゾーンが違うことによる hydration mismatch。

### 必須フィールドを省いた偽 JSON

`Problem` の `type` は必須にしてあるので、テストの偽 JSON で省くと
デコードに失敗する。**テスト側の間違い**で、実装は正しかった。

偽データは「API が実際に返す形」をそのまま書く。省略すると、
本番では起きないデコード失敗を追うことになる。

### `Int(number(kcal) ?? .nan)`

`Double.nan` を `Int` に変換すると**実行時クラッシュ**する
（Swift は変換不能を未定義動作にせず落とす）。

```swift
private func int(_ s: String) -> Int? {
    number(s).map { Int($0) }     // nil なら nil のまま
}
```

`?? .nan` でごまかさず、`Optional` のまま運ぶ。

## CI の構成

```yaml
# ロジックは Xcode を通さずに回す。速いし、UI に依存しない部分を切り分けられる
- name: Test（SPM）
  run: swift test

# 画面まで含めてコンパイルが通ることを確かめる
- name: Build（シミュレータ）
  run: xcodebuild -project Physique.xcodeproj -scheme Physique \
         -destination 'platform=iOS Simulator,name=iPhone 17' build
```

**UI は「コンパイルが通る」までしか見ていない。** SwiftUI の
スナップショットテストは、レイアウトの微差で落ちて維持コストが高い。
[CLAUDE.md](../../../CLAUDE.md) でも UI のテストは必須にしていない。

代わりに**判断を View から追い出して**、モデル側で全部テストしている
（[app-structure.md](app-structure.md#この分け方の代償)）。

## 「押せるか」は XCUITest で見る（#202）

`swift test` は**押せるかを見ていない**。`MealModel.record()` が正しくても、
ボタンがキーボードの下にあれば使えない。

### 実際に何を捕まえたか

キーボードバーに「記録」を置く前、このテストが落ちた。

```
XCTAssertTrue failed - 記録ボタンがキーボードに隠れていないこと
```

**報告される前に機械が見つけた。** `Form` の中のボタンは、キーボードが
上がると隠れる。目標シートの保存ボタンで踏んだのと同じ原因。

### `isHittable` が肝

```swift
let record = app.buttons["keyboardPrimaryAction"]
XCTAssertTrue(record.waitForExistence(timeout: 5))
XCTAssertTrue(record.isHittable, "記録がキーボードに隠れていないこと")
```

| | 何を見るか |
|---|---|
| `exists` | 要素が**ある**か |
| **`isHittable`** | **その座標を押したら本当にその要素に届くか** |

`exists` だけだと、**画面外にあっても通る**。

逆に **`List` / `Form` の中では `exists` も当てにならない** ——
行を遅延生成するので、スクロールして初めて生える
（[food-master.md](food-master.md#form-は見えていない行を作らない)）。

### テストにスクロールの回避策を書かない

```swift
if !add.waitForExistence(timeout: 3) { app.swipeUp() }   // ← 書かない
```

これを書いたせいで、実機の「引数を足すが押せない」を緑のまま見逃した（#217）。
**出ないこと自体が症状**なので、回避策を書いた時点でテストの意味が無くなる。

「開いた直後に押せるか」が見たいことなら、そう書く。

### `isHittable` でも足りない。**押した結果まで見る**

`isHittable` は「その座標を押したら届くか」までしか見ない。
**「届くのに action が呼ばれない」は拾えない。**

実際に踏んだ（#217）。`dismissesKeyboardOnTap` の `TapGesture` が
`Form` の中のコントロールからタップを奪っていて、
`isHittable` は true のまま何も起きなかった。

**`Toggle` は `value` を見る**（`"0"` / `"1"`）。ただし Form の Toggle は
行の中央を押しても切り替わらない（iOS の標準の挙動）ので、
`coordinate(withNormalizedOffset:)` でスイッチ本体を押す。

```swift
add.tap()

XCTAssertTrue(
    app.textFields["componentName"].waitForExistence(timeout: 5),
    "押すと引数の入力欄が増えること"
)
```

**操作の入口を足したら、押した結果まで書く。** 出るはずのものが出る、
消えるはずのものが消える、のどちらかを1行足すだけでよい。

### 「押せない」を3つに割る

原因は3通りある。**推測せずに一度で切り分ける。**

`@State` のカウンタをボタンに足して、画面に出す。

```swift
@State private var taps = 0

Button { taps += 1; model.addFoodComponent() } label: { ... }
...
Text("引数 taps=\(taps) count=\(model.foodComponents.count)")
```

| 出力 | 原因 |
|---|---|
| `taps=0` | **action が呼ばれていない**（タップが奪われている） |
| `taps=1 count=0` | action は呼ばれた。モデルへの反映が失敗 |
| `taps=1 count=1` | 反映済み。描画側の問題 |

`taps` は `@State` なので、**再描画されているかどうかも同時に分かる。**

### 画面が閉じていないか確かめる

`app.debugDescription` を撮ると、ツリーの頂点でどの画面にいるかが分かる。

```swift
print(app.debugDescription)
```

`NavigationBar ... identifier: 'マスタに登録'` が無ければ、その画面はもう無い。
#217 では「押すとシートごと閉じる」をこれで確定させた。

### 名前で引かない。識別子を振る

「記録」は3つあった。

| | |
|---|---|
| タブバーの「記録」 | トレーニング記録タブ |
| `Form` の中の「記録」 | キーボードに隠れる |
| キーボードバーの「記録」 | |

`app.buttons["記録"]` はこのどれかを掴む。どれかは**実行するまで分からない**。

```swift
.accessibilityIdentifier("recordButton")
.accessibilityIdentifier("keyboardPrimaryAction")
```

`Num` のような自作の部品も同じ。ラベル（`Text`）と `TextField` が別要素なので、
ラベルでは引けない。**並び順（`element(boundBy:)`）も脆い** —— 欄が1つ増えるとずれる。

### 認証と通信を迂回する

**`#if DEBUG` ＋ 起動引数。** Release ビルドには入らない。

```swift
#if DEBUG
if UITestSupport.isActive {
    _auth = State(initialValue: UITestSupport.makeAuth())
    return
}
#endif
```

本番の経路は変えない。既存の `HTTPTransport` / `SessionStore` の protocol に
偽物を挿すだけで、**画面側のコードは触らない**。

偽の transport は**記録した内容を覚える**。「記録したら一覧に出る」を見たいので、
毎回同じものを返すだけでは足りない。

### `NSLock` は async の中でロックできない

```swift
// ❌ Swift 6 でコンパイルエラー
func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
    lock.lock(); defer { lock.unlock() }
```

```
error: instance method 'lock' is unavailable from asynchronous contexts
```

`withLock` なら同期のスコープに閉じるので通る。

```swift
let (json, status) = lock.withLock {
    respond(path: path, method: method, body: body)
}
```

### テストが機能するかを確かめる

**バグを意図的に戻して、落ちることを見る。**

```console
$ # キーボードバーから「記録」を外す
$ xcodebuild test -only-testing:PhysiqueUITests/MealInputTests/test_PFCを入れて記録できる
** TEST FAILED **
```

落ちなければ、そのテストは何も守っていない。`swift test` の Red を確認するのと
同じ理由（[CLAUDE.md](../../../CLAUDE.md#失敗を確認する理由)）。

### 対象を広げない

| | 1本あたり |
|---|---|
| `swift test` 124件 | **合計 0.02 秒** |
| XCUITest 6本 | **合計 95 秒**（1本 6〜32秒） |

桁が違う。**ロジックは `swift test` が見ている**ので、ここで見るのは
「届くか」だけにする。

### CI

```yaml
- name: UI テスト（シミュレータ）
  run: |
    set -o pipefail
    xcodebuild test ... | xcbeautify
```

**`set -o pipefail` が要る。** 無いと `xcbeautify` の終了コードだけが見られ、
テストが落ちても CI が緑になる。

落ちたときは `xcresult` を artifact に残す。CI のログだけだと
`isHittable failed` としか分からないが、`xcresult` にはスクリーンショットが入る。

## まだ無いもの

- **スナップショット**。レイアウトの微差で落ちて維持コストが高い
- **Web の UI テスト**。Playwright で本番を見る運用にしている
- **実機での HealthKit**。Personal Team では entitlement を付けられない
  （[build-config.md](build-config.md#personal-team-の制約)）

### 座標でタップするなら、外れる余地を残さない

Form の `Toggle` はスイッチ本体しか反応しないので座標で押すしかないが、
**`dx: 0.95` は CI で外れた**（#222 で発覚）。

| 指定 | 右端からの距離（行幅 370pt） | |
|---|---|---|
| `0.95` | 18pt | スイッチの縁ぎりぎり。**環境差で外れる** |
| `0.9` | 37pt | 中に入る |

スイッチは行の右端から 16pt ほど内側にある。**手元で通ったのは偶然だった。**

座標を使うときは、**当たり判定の中心を狙う**。端から数 pt の位置は、
画面サイズや余白の差で簡単に外れる。

### 下の方にある欄は、キーボードに隠れていないか疑う

```
componentAmountInput  y = 505〜539   （画面の高さ 874）
```

キーボードの高さは**環境で変わる**。CI のシミュレータは予測変換バーのぶん高く、
手元では触れていた欄が隠れる。

`exists` は true、`tap()` も例外を出さない。
**次の `typeText` が「Neither element nor any descendant has keyboard focus」で
落ちて初めて気づく**（#225）。

欄を移る前にキーボードを閉じる。

```swift
app.buttons["完了"].tap()
XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
```

**これはテストの都合ではなく、実際の使い勝手の話でもある。**
隠れている欄は利用者も押せない。テストが落ちたら、
まず「利用者はこれを押せるのか」を考える。


## タブは SF Symbol 名で引けない（#232）

`.tabItem { Label("記録", systemImage: "dumbbell") }` のタブボタンは、
**accessibility identifier を持たない。** label が「記録」になる。

```swift
app.buttons["dumbbell"]          // ✗ 一致しない
app.tabBars.buttons["記録"]       // ○
```

厄介なのは `app.buttons["dumbbell"]` が**たまに通ってしまう**こと。レイアウト途中の
一時的な状態で別の要素に当たるため、同じコードで通ったり落ちたりする。
半日これを「シミュレータの不調」「マシンの負荷」と誤診した。

## 落ちた理由が分からないときは UI ツリーを出す

`waitForExistence` が false を返すだけでは、**要素が無いのか、アプリが落ちたのか、
別の画面にいるのか**が区別できない。木を出すと一発で分かる。

```swift
let tab = app.tabBars.buttons["記録"]
if !tab.waitForExistence(timeout: 30) {
    print("DBG state=\(app.state.rawValue)")   // 4 = フォアグラウンドで動作中
    print("DBG tree=\(app.debugDescription)")
}
```

`app.state` でクラッシュかどうかが切り分けられる。木は 180 行ほど出るので、
**grep や head で切らずに全部ファイルに落として見る**こと。
切った結果、肝心の `TabBar` が表示範囲の外にあって2回見落とした。

## 並べ替えのドラッグは UI テストで見ない（#247）

`press(forDuration:thenDragTo:)` は `Form` / `List` の中で不安定で、**落ちても
製品の問題か XCUITest の問題か判別できない。** 判別できないテストは、赤を無視する
習慣を作るだけなので持たない。

代わりに:

- **並び替えのロジック**は `swift test` で見る。`move(fromOffsets:toOffset:)` は
  SwiftUI の拡張なので、モデル側に自前で持つとテストできる
- **UI テストで見るのは「行が出るか・押せるか」まで**

```swift
// PhysiqueCore は SwiftUI に依存しない（swift test で回すため）
static func moved(_ list: [Row], from source: IndexSet, to destination: Int) -> [Row]
```

## 行に identifier を付けると子が引けなくなる（#256）

`HStack` に `.accessibilityIdentifier` を付けると、**中の `TextField` までその
identifier で上書きされる。**

```swift
HStack {
    TextField("", text: $w).accessibilityIdentifier("weightInput")
    TextField("", text: $r).accessibilityIdentifier("repsInput")
}
.accessibilityIdentifier("setRow")   // ✗ 子が全部 setRow になる
```

ツリーを見ると分かる。

```
TextField, identifier: 'setRow'      ← weightInput のつもりだった
StaticText, identifier: 'setRow', label: 'kg'
```

行そのものを引く必要が無いなら**付けない**。必要なら
`.accessibilityElement(children: .contain)` を併用する。

## Form に行を足す場所は「上」でも「下」でも駄目（#262）

「写真から」「ざっくり」を入力セクションから別の場所に移すとき、2回失敗した。

| 置き場所 | 何が起きたか |
|---|---|
| 記録ボタンより**下** | **その入口自体が画面外**に落ちて押せない |
| 入力欄より**上** | 押し下げられて **`pickFromMaster` が押せない** |

**Form の縦幅は有限なので、行を足す限り問題が移動するだけ。**
行数に影響しない場所＝**ツールバー**に逃がした。

```swift
.toolbar {
    ToolbarItem(placement: .principal) { dateNav }
    ToolbarItem(placement: .topBarTrailing) { unknownMacrosMenu }  // Menu
}
```

UI テストは `menu.tap()` を挟む。メニューの中身は開くまで木に出ない。

## 行を1つ足すと記録ボタンが押せなくなる（#253 で再発）

食事の入力セクションに「写真から」を1行足したら、
`test_キーボードの上でもForm内でも記録できる` が落ちた。**記録ボタンが
キーボードの下に落ちていた**（#202 で踏んだのと同じ事故）。

このテストは `isHittable` だけでなく **押した結果まで**見ているので検出できた。

```swift
inForm.tap()
XCTAssertTrue(app.staticTexts["30g"].waitForExistence(timeout: 5),
              "Form の中の記録ボタンが本当に効くこと")
```

**入力セクションに行を足すときは1行に収める。** 2つの入口なら `HStack` に並べる。
説明文は記録ボタンより**下**に置く。

## シートの中からシートを開くテストは待ちを挟む（#276）

`test_種目をマスタに登録してそのまま使える` が CI で**2回、別の箇所で**落ちた。
どちらもローカルでは緑。

| 落ちた場所 | 原因 |
|---|---|
| 登録後の入力欄 | シートが2枚閉じる途中を見ていた |
| 登録画面の名前欄 | シートの中からシートが開き切る前に見ていた |

**要素そのものではなく、画面が開いた／閉じたことを先に待つ。**

```swift
// 開く
XCTAssertTrue(app.navigationBars["種目を登録"].waitForExistence(timeout: UITimeout.slow))
// 閉じる
XCTAssertTrue(app.navigationBars["種目を足す"].waitForNonExistence(timeout: UITimeout.slow))
```

`waitForNonExistence` を使う。`expectation(for:evaluatedWith:)` は
`XCTestCase` が `Sendable` でないため Swift 6 で警告になる。

## システムのダイアログが出るものは全部偽物を挿す（#288）

CoreLocation は最初からそうしていたが、**HealthKit を挿し忘れていた。**
手元のシミュレータは過去に許可済みで通り、**CI の素のシミュレータでだけ落ちた。**

```swift
private var health: HealthSource {
    #if DEBUG
    if UITestSupport.isActive { return UITestSupport.makeHealth() }
    #endif
    return HealthKitSource()
}
```

判断は `HealthSync` のテストが見ているので、偽物は「1件返す」程度でよい。
UI テストで見るのは**押したら結果が出るか**だけ。

**手元で通って CI で落ちたら、まずシステム権限を疑う。**

## 入口ごとに1本足さない

UI テストが 14本まで増え、**CI で約5分**かかるようになった（#227）。
「操作の入口が増えたので1本足す」を繰り返した結果で、同じ手順を何度も踏んでいた。

| いまのテスト | 重なり |
|---|---|
| `マスタから選ぶ場所が押せる` | 一覧が開くところまで |
| `マスタに登録する画面が開く` | ↑ を含む |
| `引数を足す場所が押せる` | ↑↑ を含む |

**通しのテストの経路上で `isHittable` を見る**方がよい。

```swift
let pick = app.buttons["pickFromMaster"]
XCTAssertTrue(pick.isHittable, "押せる位置にあること")
pick.tap()
...
let register = app.buttons["openFoodRegister"]
XCTAssertTrue(register.isHittable, "登録が押せる位置にあること")
```

14本 → 8本、196秒 → 137秒。**網は落としていない。**

### 並列化は逆効果（計測済み）

| | 所要 |
|---|---|
| 直列 | **196秒** |
| `-parallel-testing-enabled`（ワーカー4） | **347秒** |

シミュレータをクローンして複数起動するコストが、短縮分を上回る。
**この規模では入れない。**

> 計測を2回失敗した。1回目はフルビルド込み、2回目は裏で実機ビルドが動いていた。
> **何も走っていない状態で測る。**

### iOS に関わらない PR では回さない

`ios/` `openapi.yaml` `ci.yml` のどれも変わっていなければ UI テストを飛ばす。

**ジョブごと skip にしない。** 必須チェック扱いのときにマージが止まる。
ジョブは走らせたまま、重い段だけ `if:` を付ける。

## iOS 26 のシミュレータにはカメラがある（#377）

**状況**: 食事を撮る画面は、開いた瞬間にカメラを開く（`cameraIsAvailable` が true のとき）。
UI テストは「シミュレータにはカメラが無い」前提で、テスト用の写真のボタンを押していた。
iOS 26.5 のシミュレータでは `UIImagePickerController.isSourceTypeAvailable(.camera)` が true になり、
**システムのカメラ画面がフォームを覆って、ボタンが `not hittable` で落ちた。**
録画（xcresult の添付）のコマを見るまで原因が分からなかった。

**その後**: 2026-11-28 に、カメラを自動で開くこと自体をやめた（撮ってある写真を選ぶことも多いため）。
下の分岐も消した。シミュレータにカメラがあることと、Release でだけ落ちる罠は今も当てはまる。

**判断（当時）**: UI テスト中はカメラを自動で開かない。`UITestSupport` は `#if DEBUG` の中にしか無いので、
参照する側も分岐させる。

```swift
private var isUITesting: Bool {
    #if DEBUG
    UITestSupport.isActive
    #else
    false
    #endif
}
```

**理由**: 素で `UITestSupport.isActive` と書くと、Debug は通って **Release のビルドだけが落ちる**
（`cannot find 'UITestSupport' in scope`）。UI テストも `xcodebuild build` も Debug なので気付けない。
`-configuration Release` でも1回ビルドする。

## 落ちた UI テストは xcresult の録画を見る

`xcodebuild test` の出力は「押せない」「見つからない」しか言わない。画面で何が起きていたかは
xcresult の添付（録画・UI の階層）にある。

```bash
R=$(ls -td ~/Library/Developer/Xcode/DerivedData/Physique-*/Logs/Test/*.xcresult | head -1)
xcrun xcresulttool export attachments --path "$R" --output-path /tmp/xc
ffmpeg -i /tmp/xc/*.mp4 -vf "fps=1,scale=360:-1" /tmp/xc/f_%02d.png   # 1秒ごとのコマ
```

録画はコマがまばらで、`-ss` で時刻を指定すると何も出ないことがある。`fps=1` で全部書き出して
最後の方を見る。

## 行が増えた直後のタップは届かないことがある

写真を1枚足すとサムネイルの行が現れ、下の行がずれる。その最中に `tap()` すると、
`isHittable` は true なのに**タップが空振りする**（押したはずのボタンが押されていない）。
押せる状態が続くまで待ってから押す。

```swift
let hittable = NSPredicate(format: "isHittable == true")
XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: hittable, object: element)], timeout: 15)
```

## iOS 26 の confirmationDialog はボタンが2つ見つかる

`app.buttons["confirmDiscardDraft"].tap()` が `Multiple matching elements found` で落ちる。
同じボタンが階層に2回出てくる。`.firstMatch` で取る。
