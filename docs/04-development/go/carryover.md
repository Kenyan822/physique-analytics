# 前日の超過分を目標から引く（N-10）

## 「目標を出せない」を独自のエラー型で区別する

**状況**: `GetDailyTargets` は「フェーズも手動目標も無い」ときに 422 を返していた。
前日の超過分を出すために、同じ計算を前日についても呼びたい。ところが前日に目標が無いのは
エラーではなく「引けるものが無い」なので、422 の応答を作る前の段階で区別したい。

**判断**: 計算を `dailyTargets(ctx, date, withAvailable)` に切り出し、目標を出せないときは
独自の型 `*noTargetError` を返す。呼ぶ側が `errors.As` で見分けて、
GET は 422、前日の計算は「超過なし」として扱う。

```go
type noTargetError struct{ err error }

func (e *noTargetError) Error() string { return e.err.Error() }

day, err := s.dailyTargets(ctx, prev, false)
var noTarget *noTargetError
if errors.As(err, &noTarget) {
	return nil, nil // 前日に目標が無い → 引けない
}
```

**理由**: 応答の型（`GetDailyTargets422…`）を返す関数のままだと、呼ぶ側は型アサーションで
中身を取り出すことになり、どの応答が「目標が無い」なのかが呼ぶ側に漏れる。
エラーの型で表せば、HTTP の形に変えるのは端の 1 か所で済む。
`errors.Is` は値（番兵エラー）の比較、`errors.As` は型で探す、という使い分け。

## 前日を組み立てるときは前々日まで辿らない

`dailyTargets` は「まだ引いていない前日の超過分」も添えるので、前日を組み立てる中で
同じ関数を呼ぶと前々日、その前…と辿ってしまう。引数 `withAvailable` を false にして、
**1 日分だけ**で止める。再帰の深さを型で縛れないので、引数で明示する。

## `max` は組み込み関数

```go
max(t.Kcal-c.Kcal, 0) // float32 のまま。math.Max は float64 だけ
```

Go 1.21 から `min` / `max` が組み込みになった。`math.Max` は `float64` しか受けないので、
`float32` の値を変換し直す必要が無くなった。
