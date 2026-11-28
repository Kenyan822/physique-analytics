# 食事の下書き（写真をエージェントに渡す）

要件 N-06 / [ADR-0019](../../06-adr/0019-meal-agent.md) の iOS 側（#377）。
写真を撮って閉じるだけで、約1分後に「店・メニュー・PFC の提案」が確認待ちに出る。

```
食事の画面 ─ 📷 ─▶ MealDraftComposeSheet ── POST /v1/meal-drafts ──▶ 閉じる
          └ 🗂(n) ─▶ MealDraftListSheet ─▶ MealDraftDetailView
                        GET /v1/meal-drafts        │ 記録する  → POST …/confirm
                                                   │ 文章で直す → POST …/messages → 推定中 → 取り直し
                                                   └ 破棄      → DELETE
```

判断は `MealAgentDraftModel.swift`（`MealDraftComposer` / `MealDraftsModel` / `MealDraftDetailModel`）
にあり、`swift test` で見ている。画面（`MealDraftViews.swift`）と MapKit（`MapKitPlaceSearch.swift`）は
`Package.swift` で外してある。

## API の `MealDraft` は Swift では `MealAgentDraft`

**状況**: `openapi.yaml` のスキーマ名は `MealDraft`。ところが Swift 側では既に
「入力中の1件」（`MealModel.swift`）が `MealDraft` を名乗っていた。

**判断**: API の方を `MealAgentDraft` にした。

**理由**: Swift の型は**モジュール単位の名前空間**しか持たない。同じモジュールに
同名の型は置けない（Go のようにパッケージで分けていないので、ファイルを分けても衝突する）。
既存の `MealDraft` は画面のあちこちが触っているので、新しい方を変える方が差分が小さい。
他の型（`MealDraftStatus`・`MealDraftItem`…）は衝突しないので API の名前のまま。

## 写真の EXIF は「縮める前」に読む

```swift
mealTakenAt(photos)            // 元のデータから EXIF を読む
photos.map { jpegForDraft($0) } // そのあとで JPEG に直す
```

`CGImageSourceCreateThumbnailAtIndex` で作り直した画像には**メタデータが付いてこない。**
縮めてから読むと必ず nil になり、時刻はいつも「今」になる。

同じ理由で、カメラから受け取った写真にも EXIF は無い。
`CameraPicker` は `UIImage.jpegData` で作り直しているので落ちる。
こちらは撮ったその場なので「今」で正しい。

### `DateTimeOriginal` は時差を持たない

```
DateTimeOriginal   = "2026:11:28 12:30:00"   ← どこの 12:30 か分からない
OffsetTimeOriginal = "+09:00"                ← iOS 13 以降のカメラは付ける
```

オフセットがあればそれに従い、無ければ端末の時差で読む。`DateFormatter` は
`locale = en_US_POSIX` にしないと、端末の暦の設定（和暦など）で読み違える。

### 複数枚なら一番早い時刻

料理 → 食後 → レシートの順に撮るので、食べ始めは最初の1枚。**並び順ではなく時刻で選ぶ。**
ライブラリから選ぶと、選んだ順が撮影順とは限らない。

## 小さくても JPEG に作り直す

写真からの推定（`/v1/meals/estimate`）で使っていた `downscaleForEstimate` は**長辺が上限以下ならそのまま返した。** 縮める必要が無いから。
（推定の経路は 2026-11-28 に iOS から消し、写真は下書きに一本化した。`downscaleForEstimate` も一緒に消した。）

ところが下書きのサーバは HEIC を弾く（エージェントが読めない）。iPhone のライブラリは
既定で HEIC なので、小さい HEIC がそのまま素通りして 422 になる。
`jpegForDraft` は大きさに関係なく作り直す。

テストでは macOS で HEIC を実際に作って確かめている（`CGImageDestination` は macOS でも
HEIC を書ける）。

```swift
let heic = photoWithEXIF(dateTimeOriginal: nil, type: .heic, width: 128, height: 96)
try #require(type(of: heic) == UTType.heic.identifier, "この環境で HEIC を作れること")
```

## `T??` で「空欄」と「読めない」を分ける

```swift
/// 空欄は「値なし」（`.some(nil)`）、読めなければ nil
private func optional<T>(_ s: String, _ parse: (String) -> T?) -> T?? {
    let t = s.trimmingCharacters(in: .whitespaces)
    if t.isEmpty { return .some(nil) }
    guard let v = parse(t) else { return nil }

    return .some(v)
}

guard let k = optional(kcal, Int.init) else { return nil }  // 読めない → 送らない
item.kcal = k                                               // 空欄なら nil を入れる
```

kcal の欄が「空」なら送らない（サーバが PFC から補う）が、「4o」のように**読めない**なら
送らずに止めたい。`Int?` 1段では両方 nil になって区別できない。

`guard let` が外すのは外側の1段だけなので、`k` は `Int?` になる。
Python なら番兵オブジェクトを使うところ。

## `Task.value` は途中で見捨てられない

**状況**: 画面を開いたら裏で店を引き始め、「送る」を押したときに終わっていなければ
**最大3秒だけ**待ちたい。

最初に思いつくのはタスクグループで競わせる形。

```swift
// だめ。3秒で抜けない
await withTaskGroup(of: Void.self) { g in
    g.addTask { await placesTask.value }
    g.addTask { try? await Task.sleep(for: .seconds(3)) }
    await g.next()
    g.cancelAll()
}
```

**タスクグループは子が全部終わるまで戻らない。** `cancelAll()` は子に「止まってほしい」と
伝えるだけで、`await placesTask.value` は取り消しに反応しない（待っている先は別のタスク）。
結局、店を引き終わるまで抜けられない。

**判断**: 旗を見て抜ける。

```swift
let deadline = ContinuousClock.now + limit
while lookingUpPlaces, ContinuousClock.now < deadline {
    try? await Task.sleep(for: .milliseconds(100))
}
```

`@MainActor` のモデルなので旗の読み書きに競合は無い。JavaScript の `Promise.race` は
負けた方を待たずに進むので、その感覚で書くと踏む。

## 取り直しは `.task(id:)` に任せる

```swift
.task(id: model.draft.status) { await model.pollWhileEstimating() }
```

- **状態が変わるたびに付け直す。** 修正を送って `proposed → pending` になれば、また取り直しが始まる
- **画面を閉じたら止まる。** `.task` は消えるときに cancel し、待っている `Task.sleep` が
  `CancellationError` を投げる。そこで抜ける

```swift
while draft.status.isEstimating {
    do { try await sleep(interval) } catch { return }   // 閉じたらここで抜ける
    guard !Task.isCancelled else { return }
    await reload()
}
```

`sleep` は引数で差し替えられるようにしてある。テストでは「すぐ返す」と
「`CancellationError` を投げる」を渡し、**数秒待たずに**止まり方を見る。

## 開くたびの取り直しで入力を消さない

詳細を開いたら1回取り直す（写真の署名付きURLは短期で、一覧のものは切れていることがある）。
そのたびに入力欄を提案から作り直すと、**直しかけの数字が消える。**

作り直すのは `status` か `updatedAt` が変わったときだけにした。

## `options` が無いと合成の `Decodable` は落ちる

`MealDraftItem.options` は `openapi.yaml` で required ではない。`[String]` のまま
合成の `init(from:)` に任せると、キーが無いだけで `keyNotFound` になる。

```swift
options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
```

`[String]?` にすれば通るが、使う側が毎回 `?? []` を書くことになる。読むところで1回だけ埋める。

## 知らない enum は `unknown` に倒す

`MealDraftStatus`・`MealDraftPhotoRole`・`MealProposalConfidence` の3つとも、
`MealSource` と同じ形にした（CLAUDE.md「サーバを先に出す」）。
**サーバが enum を増やしたとき、一覧が丸ごと読めなくなる**のを防ぐ。

## `remove(atOffsets:)` は SwiftUI の拡張

`List` の `.onDelete` で渡ってくる `IndexSet` をそのまま消せる `Array.remove(atOffsets:)` は、
**Foundation ではなく SwiftUI が足している。** モデルに書くと `swift test`（macOS・SwiftUI を
import しない）で「no exact matches」になる。

```swift
for i in offsets.sorted(by: >) where items.indices.contains(i) {
    items.remove(at: i)
}
```

後ろから消すのは、前から消すと残りの添字がずれるため。

## Swift 6 では `static let` の `ISO8601DateFormatter` が通らない

```swift
private static let rfc3339 = ISO8601DateFormatter()   // error: not concurrency-safe
```

`ISO8601DateFormatter` は `Sendable` ではない（中に変更できる状態を持つ）。
グローバルや `static` に置くと、どのスレッドからでも触れてしまうので Swift 6 は弾く。

`Date.formatted(.iso8601)` は値型の `FormatStyle` なので、そもそも共有しない。
既定で `2026-11-28T03:30:00Z`（UTC・秒まで）になり、Go の `time.RFC3339` でそのまま読める。

## 緯度経度は型の段階で持たせない

`NearbyPlace` は**名前と距離だけ**を持ち、座標を持たない。`MealDraftUpload` にも座標の置き場が無い。
送る側に座標が無ければ、うっかり送ることもできない（[location.md](location.md) と同じ方針）。

座標が渡るのは MapKit（Apple）だけ。テストは `location.md` と同じく、送った URL と本文に
緯度経度の文字列が無いことを見ている。

## iOS のプラットフォームが入っていないときの型検査

Xcode 26 は iOS のプラットフォーム（シミュレータの実行環境を含む）が別ダウンロードで、
入っていないと `xcodebuild` は**どの iOS の宛先も**受け付けない。

```
error: iOS 26.5 is not installed. Please download and install the platform from Xcode > Settings > Components.
```

SDK 自体は Xcode に入っているので、型検査だけなら `swiftc` を直接呼べば通せる。

```bash
cd ios && xcrun --sdk iphonesimulator swiftc -typecheck -swift-version 6 \
  -target arm64-apple-ios17.0-simulator -D DEBUG Physique/Sources/*.swift
```

ビルドの代わりにはならない（リンク・Info.plist・アセットは見ない）。UI テストは
シミュレータが要るので、`xcodebuild -downloadPlatform iOS` で入れるまで回せない。

## 店の候補は、写真を撮った場所から引く

**状況**: 最初は「今いる場所」の周りで店を探していた。後からライブラリの写真を送ると、
今いる場所（家など）の店が候補になってしまう。

**判断**: 写真の EXIF に位置（GPS）があれば、**一番早く撮った写真の場所**の周りで引く。
無ければ今いる場所で引く（アプリのカメラで撮った写真には位置が入らないが、その場で撮っているので正しい）。

- GPS の度は**絶対値**で入っていて、南緯・西経は `GPSLatitudeRef` / `GPSLongitudeRef`（`S` / `W`）で表す。
  Ref を見ないと南半球・西半球で符号が逆になる
- 撮った場所で引くなら**位置情報の許可は要らない**（MapKit の検索は許可なしで使える）。許可を誘うボタンも出さない
- 緯度経度は今までどおり送らない。撮った場所から引いた場合も、テストで固定した

## Swift Testing の `#expect` は、`!` と `??` を混ぜた式を正しく評価しないことがある

```swift
#expect(!(req.url?.absoluteString ?? "").contains("34.71"))
// Expectation failed: !(… → "http://api.test/v1/meal-drafts").contains("34.71") → <not evaluated>) → ()
```

URL に `34.71` は含まれていないのに落ちた。マクロが式を分解して値を表示する途中で、評価がおかしくなる。
**値をいったん変数に入れてから確かめる。**

```swift
let url = req.url?.absoluteString ?? ""
#expect(!url.contains("34.71"))
```

## エージェントの質問に、選択肢をまとめて選んでから1回で答える

**状況**: エージェントが「サイズは？」「ミルクは？」のように、選択肢つきで聞いてくる（ADR-0019・#396）。

**判断**: 選択肢を押しても、すぐには送らない。全部選んでから「答えて推定し直す」で1回だけ送る。
送る中身は「質問 → 答え」の文章にし、一言・修正と同じ口（messages）に入れる。

**理由**: 送るたびに最初から推定し直す（数秒〜1分）。3 つの質問に押すたび送ると 3 回走り、
途中の提案がちらつく。答えを文章にするのは、エージェントにとって一言と区別する理由が無いから。

- **Form の行の中にボタンを並べるときは `.buttonStyle(.bordered)` にする。** 付けないと行全体が1つのボタンになり、
  どの選択肢を押しても同じになる
- 選択肢の長さがまちまち（「豆乳(調製豆乳)に変更」など）なので、`Layout` で折り返す
- 欄が増えると、下の行（修正の欄・破棄）が画面外に押し出される。**Form は画面外の行を作らない**ので、
  UI テストは `exists` を見る前に下へ送る

## 記録したら、記録した日を開いて一言出す

**状況**: 確認待ちで「記録」を押すと、下書きが一覧から消えるだけだった。記録されるのは写真の撮影日
（11/25 に撮った写真なら 11/25 の朝食）で、食事の画面は今日のまま。利用者は「消えた」
「食事の画面に登録されていない」と受け取った。

**判断**: 記録したら確認待ちのシートを閉じ、食事の画面の日付を記録した日に切り替え、
「11/25 の朝食に記録しました」を画面の上に 4 秒だけ重ねる。区分が無い・揃っていないときは
「11/25 に記録しました」。文と日付は `DraftRecordedNotice`（swift test で見ている）が決める。

- **`.overlay(alignment: .top)` で重ねる。`.safeAreaInset` や Form の行にしない。** どちらも中身を押し下げ、
  記録ボタンがキーボードの下に落ちる事故（#202）の種になる。重ねる方は `.allowsHitTesting(false)` で
  下の行のタップを奪わない
- **日付が変わるときはモデルで読み込まない。** 画面の `.task(id: model.date)` が読むので、
  モデルでも読むと2回になる。日付が同じときだけ `.task(id:)` が走らないので、モデルで読む
- 下書きの詳細から一覧へは `onClose: ([Meal]) -> Void` で記録した食事を渡す（破棄は空）。
  以前は `Bool` だったので、どの日に入ったかを呼ぶ側が知る手段が無かった

## 写真からの推定（/v1/meals/estimate）を消した

2026-11-28、✨ メニューの「カメラで撮る」「写真から選ぶ」と、その裏の推定（`MealModel.estimate`・
補足シート・`APIClient.estimateMeal`・`MealEstimate`・`downscaleForEstimate`）を iOS から消した。
写真の入口は左上のカメラ（下書き）だけにする。入口が2つあると、どちらを使えばよいか迷い、
古い方は量の聞き返しも店の候補も無い。

「入力をリセット」は ✨ メニューの中にあって気付かれなかったので、キーボードの上のバーにも出した
（`keyboardFocusBar` の `secondary`）。主操作の「記録」とは離して左に置く。押し間違えても取り消せるが、
押し間違えないに越したことはない。

## 写真なしで、一言だけから送る（#402）

**状況**: 写真を撮り忘れた食事も、エージェントに頼みたい（「吉野家のチゲ鍋定食」と打てば足りる）。
サーバは「写真か一言のどちらかがあればよい」に変わった（写真 0 枚・一言ありは 201、両方無しは 422）。

**判断**: `MealDraftComposer.canSubmit` を「写真がある、または一言が空白以外」にした。
空白だけの一言では押せない（`whitespacesAndNewlines` で削ってから見る。全角の空白も含まれる）。
写真 0 枚のときは multipart に `photos` のパートが入らない。`APIClient.createMealDraft` は
写真を `for` で足しているだけなので、元からそうなっていた（テストで固定した）。
食べた時刻は写真が無ければ送った時刻（`mealTakenAt` の既定のまま）。

**理由**: 一言の欄の説明（footer）に「写真なしでも送れる」と書き、行は足していない（#202）。
