# CSV の読み書き

`api/internal/csvio`（workouts.csv などの書き出し・取り込み）で学んだこと。

## `strconv.ParseBool` は `true` / `false` 以外も受け付ける

```go
strconv.ParseBool("true")  // true
strconv.ParseBool("True")  // true（pandas の to_csv が書く形）
strconv.ParseBool("1")     // true
strconv.ParseBool("t")     // true
strconv.ParseBool("yes")   // エラー
strconv.ParseBool("")      // エラー
```

受け付けるのは `1 t T TRUE true True` と `0 f F FALSE false False`。
pandas が書いた `True` / `False` もそのまま読める。

**空文字はエラーになる。** 「空欄は false」としたいなら、呼ぶ前に自分で分ける。

```go
func (g getter) optBool(name string) (bool, error) {
	s := g.raw(name)
	if s == "" {
		return false, nil // 列が無い・空欄
	}
	return strconv.ParseBool(s)
}
```

書き出しは `strconv.FormatBool` で `true` / `false` に揃える。

## 既存の CSV に列を足すときは、末尾に足して「無ければ既定値」で読む

**状況**: workouts.csv に `bodyweight` を足した（#411）。過去に書き出した CSV と
`data/sample/workouts.csv` には列が無い。

**判断**: ヘッダの末尾に足し、取り込みは列が無い・空欄なら `false` として読む。
サンプル（`data/sample/`）と生成スクリプトは変えない。

**理由**: 取り込みは列を**名前**で引いている（`index[name]`）ので、列が無くても
`raw()` が空文字を返すだけで落ちない。末尾に足せば、列の位置で読む素朴な読み手
（表計算ソフトのマクロなど）も壊さない。Python の `pd.read_csv` も名前で読むので
`reference/` はそのまま動く。古いバックアップを戻せることが、バックアップの条件。
