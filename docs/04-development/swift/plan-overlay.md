# 体重グラフに計画を重ねる（P-01 / #415）

## Swift Charts で線を 2 本引くときは `series:` を分ける

```swift
LineMark(x: .value("日", p.date), y: .value("kg", p.value), series: .value("系列", "実測"))
LineMark(x: .value("日", p.date), y: .value("kg", p.value), series: .value("系列", "計画"))
```

`series:` を付けないと、`Chart` の中の `LineMark` は**全部 1 本の線**として
x の順につながる。実測の最後の点から計画の最初の点へ、斜めの線が引かれる。

## 横軸を未来まで伸ばす: `chartXScale(domain:)`

データの点は今日までしか無いので、自動の範囲だと計画の未来が切れる。
`chartXScale(domain: from...to)` で範囲を渡す。

**計画が無いときは付けない。** 自動の範囲はきりのいい値に丸めてくれるが、
自分で `min...max` を渡すとそれが無くなり、今までの見え方が変わる。
`chartXScale(domain:)` に `.automatic` を渡す型と `ClosedRange` は別の型なので、
`@ViewBuilder` の `if` で付け外しする。

```swift
@ViewBuilder
private var chart: some View {
    if plan != nil { chartBody.chartXScale(domain: xDomain) } else { chartBody }
}
```

## 日数の差を `Calendar.current` で取らない

`Calendar.current` は**端末のタイムゾーン**で数える。JST の 0 時どうしの差でも、
夏時間のある地域に端末を合わせていると 1 日ずれうる。0 時どうしなので
`timeInterval / 86400` を丸めれば足りる。

## 計画の線の起点は実測

**判断**: 最初のフェーズが始まる前の、直近の実測（最大 7 回分の平均）から引く。
**理由**: 計画を立てたときの体重から引くと、そこから外れた分がずっと残り、
「今からどう落とすか」が読めない。計画の数字そのもの（kg/週）は DB にあるので、
起点だけを実測に合わせる。
