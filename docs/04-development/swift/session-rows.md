# その日の種目の行 —— 同じ種目を2行並べる・補助を正の数で打つ

記録画面（`LogModel` / `LogView`）で、同じ日に同じ種目を別の行として並べる（#406）と、
自重の種目で補助（アシスト）を打つ（#405）を入れたときに学んだこと。

## 行の同一性を種目 id から塊の id に移す

**状況**: 画面の行（`LogModel.Row`）は `var id: UUID { exerciseId }` で、開き閉じ（`openExerciseIds`）も
セットの所属も種目 id で持っていた。同じ種目を2行並べると、2行が同じ id になる。

**判断**: 行に**塊の id**（サーバの `session_exercises.id`）を持たせ、開き閉じ・入力中の行・番号の振り直しを
すべて行の id で持つようにした。種目 id で持つのは「前回の値」（`lastByExercise`）だけ。

**理由**:

- SwiftUI の `ForEach` は `Identifiable.id` で行を見分ける。**同じ id が2つあると、片方の行の状態が
  もう片方に出る**（開いた・打ちかけの値）。コンパイラもランタイムも止めてくれない
- 前回の値は「種目の」前回なので、種目 id で持つのが正しい。行ごとに引くと同じ GET が2回飛ぶ

```swift
struct Row: Identifiable, Hashable {
    let id: UUID          // 塊の id
    let exerciseId: UUID
    ...
}
```

## サーバにまだ無い行は「仮の id」で持ち、応答で置き換える

種目リストが空の日にセットだけ記録してあると、行はセットから組む（#336 の抜け）。
このときサーバに塊は無いので、**仮に種目 id を行の id にしている**。

この仮の id を**そのまま塊の id として送ってはいけない**。塊の id は全セッションで一意なので、
別の日に同じ種目を同じ方法で並べると衝突する。仮の行は `id` を付けずに送り、
応答で振られた id に、開き閉じと打ちかけの行を**位置で**付け替える（`remapRowIds`）。

```swift
let items = rows.map {
    SessionExerciseItemInput(id: isProvisional($0) ? nil : $0.id, exerciseId: $0.exerciseId)
}
```

逆に、手で足した行は**端末で `UUID()` を振ってそのまま送る**。オフラインでも行を作れ、
サーバはその id で塊を作る（セットの id と同じ考え方・ADR-0014）。

## 足したばかりの項目は `decodeIfPresent` に既定値を添える

`SessionExercise` に `id` を足した。合成の `Codable` は `let id: UUID` のキーが無いと
**decode ごと投げる**ので、塊を返さない古いサーバに当たると種目リストが1件も読めなくなる。

```swift
init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    exerciseId = try c.decode(UUID.self, forKey: .exerciseId)
    // 古いサーバは1種目1行だったので、種目 id が塊の代わりになる
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? exerciseId
    ...
}
```

**`init(from:)` を本体に書くと、メンバワイズ init が消える**（[food-master.md](food-master.md) と同じ）。
テストやモデルの中で作るために、メンバワイズ相当の `init` も自分で書く。

## 符号は欄に持たず、送るときに付ける

補助は「体重に足す差分」が負になる（補助 20kg = -20）。欄に `-20` を出すと、ジムで打ち直すときに
**符号を消してしまう**（数字キーボードには `-` が無い）。

欄の文字列は常に正の数にして、「加重 / 補助」は `Bool` で別に持ち、送る値は計算プロパティで作る。

```swift
var signedWeightKg: Double? {
    guard let w = weightKg else { return nil }
    return bodyweight && assist ? -abs(w) : w
}
```

読み込むときは逆に、`weightKg < 0` なら `assist = true` にして `abs` を欄に入れる。
自重をやめたら `assist` も落とす（自重でない負の重さはサーバが 422 で弾く）。

## UI テストで「ボタンの表示が変わった」を見る

「加重」を押したら「補助」に変わる、を見たい。`app.buttons["補助"]` は identifier でも引くので、
`accessibilityIdentifier` を付けたボタンでは当たらないことがある。identifier で絞ってから、
label を述語で見る。

```swift
app.buttons.matching(identifier: "assistToggle")
    .matching(NSPredicate(format: "label == %@", "補助"))
    .firstMatch.waitForExistence(timeout: UITimeout.normal)
```
