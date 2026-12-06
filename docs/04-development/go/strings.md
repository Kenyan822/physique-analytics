# 文字列

## `len(s)` はバイト数。文字数は `utf8.RuneCountInString`

```go
s := "あいう"
len(s)                         // 9（UTF-8 で 1 文字 3 バイト）
utf8.RuneCountInString(s)      // 3
```

Go の `string` は**バイト列**で、`len` はバイト数を返す。メモの上限（#414）を
`len(body) > 20000` で書くと、日本語は約 6666 文字しか書けなくなる。

上限を揃える相手も文字数で数えている。

| 場所 | 数え方 |
|---|---|
| openapi.yaml の `maxLength` | JSON Schema の定義で文字数（コードポイント） |
| Postgres の `char_length(body)` | 文字数 |
| Swift の `String.count` | **書記素クラスタ**（絵文字の合成は 1 つ）。Go のルーン数より少ないことがある |

**Swift と Go で数え方がずれる**ので、クライアントで上限を見せるなら
`unicodeScalars.count` を使うと Go / Postgres と一致する。

Python の `len(str)` は文字数（コードポイント）を返すので、ここで迷わない。
TypeScript の `str.length` は **UTF-16 のコード単位**で、絵文字は 2 になる。
