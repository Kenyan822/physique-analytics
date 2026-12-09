# 前日の超過分を次の日の記録に足す（N-10）

## 「目標を出せない」を独自のエラー型で区別する

**状況**: `GetDailyTargets` は「フェーズも手動目標も無い」ときに 422 を返していた。
前日の超過分を出すために、同じ計算を前日についても呼びたい。ところが前日に目標が無いのは
エラーではなく「足せるものが無い」なので、422 の応答を作る前の段階で区別したい。

**判断**: 計算を `dailyTargets(ctx, date, withAvailable)` に切り出し、目標を出せないときは
独自の型 `*noTargetError` を返す。呼ぶ側が `errors.As` で見分けて、
GET は 422、前日の計算は「超過なし」として扱う。

```go
type noTargetError struct{ err error }

func (e *noTargetError) Error() string { return e.err.Error() }

day, err := s.dailyTargets(ctx, prev, false)
var noTarget *noTargetError
if errors.As(err, &noTarget) {
	return nil, nil // 前日に目標が無い → 足せない
}
```

**理由**: 応答の型（`GetDailyTargets422…`）を返す関数のままだと、呼ぶ側は型アサーションで
中身を取り出すことになり、どの応答が「目標が無い」なのかが呼ぶ側に漏れる。
エラーの型で表せば、HTTP の形に変えるのは端の 1 か所で済む。
`errors.Is` は値（番兵エラー）の比較、`errors.As` は型で探す、という使い分け。

## 前日を組み立てるときは前々日まで辿らない

`dailyTargets` は「まだ足していない前日の超過分」も添えるので、前日を組み立てる中で
同じ関数を呼ぶと前々日、その前…と辿ってしまう。引数 `withAvailable` を false にして、
**1 日分だけ**で止める。再帰の深さを型で縛れないので、引数で明示する。

## `max` は組み込み関数

```go
max(consumed-target, 0) // float32 のまま。math.Max は float64 だけ
```

Go 1.21 から `min` / `max` が組み込みになった。`math.Max` は `float64` しか受けないので、
`float32` の値を変換し直す必要が無くなった。

## 「食べた側に足す」を、記録の表に入れずに実現する

**状況**: 最初は超過分を翌日の目標から引いていた。実機で触ってもらうと、
目標の数字が日によって動くより、普段の記録と同じく「食べた側」に積まれる方が分かりやすいと分かった。

**判断**: 超過分は今まで通り `target_carryovers` に持ち、`dailyTargets` で
`consumed` に足して返す。目標（`target`）は触らない。食事の記録（`meals`）には入れない。

```go
out.Carryover = carry
if carry != nil {
	out.Consumed = addMacros(out.Consumed, *carry)
}
```

**理由**: 残り（目標 − 合計）は、目標から引いても合計に足しても同じ値になる。
違うのは見え方と、他の計算に漏れるかどうか。`meals` に 1 行足せば実装は最も短いが、
週次レポートの TDEE 推定は `meals` の摂取量から計算しているので、食べていない量を
二重に数えて目標がずれる。**表示用の合計にだけ足す**なら、漏れる先は
`GetDailyTargets` を通る所（端末の表示と相談の前提）に限られる。
