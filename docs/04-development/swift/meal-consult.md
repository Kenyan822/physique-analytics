# 残りの PFC からの相談（N-09）

食事タブの「今日の残り / 合計」の見出しから開く。残りの PFC から、近くのコンビニや
チェーンで買えるものと、手持ちの食品（プロテインなど）を組み合わせた提案を受け取る。
返事はサーバのジョブ（食事の下書きと同じエージェント）が 1〜2 分で書く。

## 入口は見出しに置く

**状況**: 相談の口をどこに置くか。ツールバーは撮る・確認待ち・PFC 不明・推移・設定で埋まっている。
Form に行を足すと、入力の section と記録ボタンが下に押される（#202 で踏んだ）。

**判断**: 合計の section の `header` の右端にボタンを置いた。行数は変わらない。

**理由**: 「残りを見て相談する」流れに一番近い位置で、行を増やさない。
見出しの中のボタンは当たり判定が小さくなりやすいので、`.padding(.vertical, 6)` と
`.contentShape(Rectangle())` で広げ、UI テストで `isHittable` を見る。
`header` の中は既定で大文字化（`textCase`）がかかるので `.textCase(nil)` で外す。

## 入力欄は `safeAreaInset(edge: .bottom)` で下に固定する

```swift
ScrollView { ... }
    .safeAreaInset(edge: .bottom) { composer }
```

チャットの入力欄を `ScrollView` の中に置くと、会話が長くなったとき画面外に出る。
`safeAreaInset` に置くと、スクロールの中身はその分だけ下に余白を取り、
キーボードが出ると入力欄ごと上に持ち上がる。**送るボタンがキーボードに隠れない**（#202 と同じ事故を避ける）。

## kcal を `Int` で受けない

```swift
struct ConsultMacros: Codable { let kcal: Double; ... }
```

既存の `Macros` は `kcal: Int`。相談の合計はサーバが品目から足し直して小数第 1 位で丸めるので、
`230.5` が来うる。`JSONDecoder` は `230.5` を `Int` に読めず、**相談まるごとが読めなくなる**。
型を分けて `Double` で受ける。

## 取り直しは `.task(id:)` で状態に結びつける

```swift
.task(id: model.consult?.status) { await model.pollWhileThinking() }
```

下書き（[meal-drafts.md](meal-drafts.md)）と同じ形。送ると状態が `pending` に変わり、
`.task(id:)` が前の task を cancel して新しく始める。返事が来て `answered` になれば
ループを抜ける。画面を閉じれば cancel され、待っている `sleep` が投げて抜ける。

**取り直しに失敗しても抜けない。** 抜けると `status` は `pending` のままなので、
`.task(id:)` は再開せず「考えています」が出続ける。

## 途中で差し替わった通信の結果は捨てる（世代の番号）

**状況**: 送信・取り直し・「新しい相談」が同時に起きうる。`await` の間に `consult` が
差し替わっても、戻ってきた古い結果を代入すると新しい状態を上書きする
（切り替えたのに前の相談に戻る、新しい質問が `answered` に戻されて取り直しが止まる）。

**判断**: `consult` を差し替えるたびに `generation` を 1 進め、通信の前に覚えた値と
戻ってきたときの値が違えば結果を捨てる。

```swift
let started = generation
let fetched = try await api.mealConsult(id: current.id)
guard generation == started else { continue }
consult = fetched
```

**理由**: `@MainActor` なので代入どうしは競合しないが、`await` を挟むと順番は保証されない。
`Task` を cancel する方法もあるが、送信は cancel したくない（サーバには届いている）ので、
結果を捨てる方が単純。

送っている間に打ち直した文も同じ考え方で、送る前の文と同じときだけ入力欄を空にする。
