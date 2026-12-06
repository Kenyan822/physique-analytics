# 自由メモ（G-01 / #414）

## 打つたびの保存は「端末に即書き・サーバへは止まってから」

```swift
func edit(_ new: String) {
    text = new
    defaults.set(new, forKey: "memo.unsent")   // まず端末に残す
    debounce?.cancel()
    debounce = Task { [weak self] in
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled else { return }
        await self?.flush()                     // 1 秒止まったら送る
    }
}
```

**状況**: ジムは電波が弱い。送れなかった本文を捨てると、書いたメモが消える。
**判断**: 送れるまで `UserDefaults` に残し、次に開いたときはサーバより優先して送り直す。
送っている間に打ち足した分は消さない（送った本文と今の本文が同じときだけ消す）。
**理由**: 記録（セット）は `PendingQueue` でファイルに残しているが、メモは 1 枚の文字列で
上書きしかしないので、キューにする必要が無い。最後の 1 つだけ持てばよい。

`Task.sleep` は**キャンセルされると即座に投げる**。`try?` で握って `Task.isCancelled` を
見ないと、キャンセル済みの Task も送ってしまう。

## `TextEditor` に観測可能なモデルを繋ぐときは `Binding(get:set:)`

```swift
TextEditor(text: Binding(get: { model.text }, set: { model.edit($0) }))
```

`$model.text` で直接繋ぐと、書き込みが `edit` を通らず保存の予約が走らない。
`text` を `private(set)` にしておくと、うっかり直接書く経路をコンパイラが止める。

## 裏に回る前に送る: `scenePhase`

```swift
@Environment(\.scenePhase) private var scenePhase
.onChange(of: scenePhase) { _, phase in
    if phase != .active { Task { await model.flush() } }
}
```

1 秒待っている間にアプリを閉じると、送るのが次に開いたときになる。
`.onDisappear` はタブを切り替えたときには呼ばれるが、ホームに戻ったときには呼ばれない。

## UI テストで `expectation(for:evaluatedWith:)` が Swift 6 で通らない

```
error: sending value of non-Sendable type 'MemoTests' risks causing data races
```

**状況**: ラベルが「保存済み」に変わるのを待とうとした。
**判断**: 期限つきのループで `RunLoop` を回して待つ。
**理由**: `expectation(for:evaluatedWith:)` はテストケース自身を別の文脈に渡すため、
Swift 6 の厳密な並行性チェックで落ちる。要素の出現を待つだけなら `waitForExistence` で済むが、
**ラベルの中身が変わるのを待つ**には自前で待つしかない。
