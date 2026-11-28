# MCP サーバ

Claude Code から分析するためのサーバ（[ADR-0010](../../06-adr/0010-mcp-over-analysis-ui.md)）。
`api/cmd/mcp` と `api/internal/mcpserver`。

## なぜ API ではなく DB を直接読むのか

MCP は**手元でしか動かない**。stdio で Claude Code と話すプロセスなので、

- HTTP を待ち受けない → 認証を挟む対象が無い
- API 経由にすると Cloud Run 往復とレート制限が挟まる
- 「CSV に出して分析する」往復が無くなるのが MCP を前倒しした理由そのもの

なので `repository` を直接使う。`config.LoadForMCP` が `SUPABASE_JWKS_URL` を
要求しないのはこのため。

## ツールの設計

```go
mcp.AddTool(s, &mcp.Tool{
	Name:        "weekly_volume",
	Description: "部位別の週間セット数とトン数。MEV / MRV と突き合わせた判定を返す。" +
		"MRV超の部位は削って MEV以下の部位に振り替える。総量を増やしてはいけない。",
}, func(ctx context.Context, _ *mcp.CallToolRequest, in weeklyVolumeIn) (*mcp.CallToolResult, weeklyVolumeOut, error) {
	...
})
```

### Description は LLM への唯一の入力 —— スキーマを足したら更新する

`query` ツールの Description に使えるテーブルを列挙しているが、**ここに書いていない
テーブルは事実上使われない。** LLM は DB を覗けないので、この文字列が世界のすべてになる。

マイグレーションで `meals` / `daily_metrics` / `contests` / `blood_tests` などを足したのに
Description が5テーブルのままだった時期があり、その間これらは `query` の対象外だった。
**エラーも警告も出ない。**「そのテーブルは無い」と LLM が判断して別の答えを返すだけ。

```go
// 足したらここも足す、とコメントで縛っておく
// **ここが LLM への唯一の入力。** 書いていないテーブルは事実上使われないので、
// マイグレーションでテーブルを足したらここも足す
Description: "... テーブル —— トレーニング: exercises / ... 検査: blood_tests / blood_test_items。",
```

**判断**: 自動生成（`information_schema` から組み立てる）も考えたが、やらなかった。
列挙するだけでは足りず「どう解釈するか」（論理削除・JST の日付）を添える必要があり、
そこは手で書くしかない。自動生成すると、この文脈が落ちる。

型の生成（`openapi.yaml` → Go）と違い、**Description は仕様ではなく説明**なので、
自動化の対象として筋が悪い。

### Description に「どう解釈するか」まで書く

数値だけ返しても、Claude は「セット数が多いのは良いこと」と解釈しかねない。
**MRV超は減らすべき状態**であり、総量を増やす方向の提案は誤り。
そこまで Description に書く。

ツールの説明文は、**その値を読む人間に渡す注意書きと同じもの**を書けばよい。

### 入出力は専用の構造体にする

```go
type weeklyVolumeIn struct {
	From string `json:"from,omitempty" jsonschema:"開始日 YYYY-MM-DD（JST）。省略時は7日前"`
	To   string `json:"to,omitempty" jsonschema:"終了日 YYYY-MM-DD（JST）。省略時は今日"`
}
```

`jsonschema` タグが JSON Schema の description になり、そのまま Claude に渡る。
**`openapi.WorkoutSession` をそのまま返さない。** 生成型は `deletedAt` や
`createdAt` を含んでいて、分析には要らないのにコンテキストを食う。

### 既定値は「省略できる」形にする

`from` / `to` を必須にすると毎回日付を組み立てさせることになる。
省略時は「7日前〜今日」に落とす。**今日は JST で決める**（ADR-0013）。
UTC で `time.Now()` すると日本時間の朝9時前に1日ずれる。

## `query` ツール — 事前に定義できない質問への口

ADR-0010 の理由は「知りたいことが事前に定義できない」。
固定ツールだけではその前提を満たせないので、読み取り専用の SQL を通す口を置いた。

### 3段で守る

```go
// 1. select / with で始まることを要求
if !strings.HasPrefix(lower, "select") && !strings.HasPrefix(lower, "with") { ... }

// 2. 書き込み系のキーワードを含むものを弾く
var writeKeywords = regexp.MustCompile(`(?i)\b(insert|update|delete|drop|truncate|alter|create|grant|...)\b`)

// 3. 複数文を弾く
if strings.Contains(body, ";") { ... }
```

**2 が要る理由**は、1 だけだと CTE に書き込みを隠せるから。

```sql
with x as (delete from exercises returning id) select * from x
--  ^^^^^^ select で始まっていないが with で始まっている
```

**3 が要る理由**は、`select 1; delete from exercises` が通ってしまうから。

単語境界（`\b`）で見ているのは、`created_at` のような列名に反応しないため。

### これでも完全ではない

正しいのは**接続自体を読み取り専用ロールにする**こと。
キーワードのブラックリストは、関数経由の書き込み（`select pg_sleep(...)` の類）や
将来の構文追加に追随できない。

手元でしか動かさない前提なので今はこれで足りるが、
MCP をリモートに置くなら読み取り専用ロールが必須になる。

## 確認の仕方

MCP は JSON-RPC over stdio なので、プロセスに直接流し込めば確かめられる。

```python
p = subprocess.Popen(["./mcp"], stdin=PIPE, stdout=PIPE, env={"DATABASE_URL": ...})
send({"jsonrpc":"2.0","id":1,"method":"initialize","params":{
    "protocolVersion":"2025-06-18","capabilities":{},
    "clientInfo":{"name":"probe","version":"0"}}})
send({"jsonrpc":"2.0","method":"notifications/initialized"})   # ← これを忘れると tools/list が返らない
send({"jsonrpc":"2.0","id":2,"method":"tools/list"})
```

**`notifications/initialized` を送るまでサーバは要求を受け付けない。**
初期化のハンドシェイクが完了していないため。ここで詰まりやすい。

## stdout を使わない

```go
// stdout は MCP のプロトコルが使う。ログは stderr へ出す
slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, nil)))
```

`fmt.Println` を1つ入れるだけで JSON-RPC のストリームが壊れる。
API サーバ（`cmd/server`）は stdout に JSON ログを出すので、逆になっている。

## 個人設定は任意の依存にする

```go
type Deps struct {
	Exercises *repository.Exercise
	Analysis  *repository.Analysis

	// nil でも他のツールは動く。weekly_actions だけが要求する
	Plan *plan.Plan
}
```

`weekly_actions`（要件 A-08）は目標ペースと PFC 係数が要るが、これらは
`private/config.json` にある個人データ（[ADR-0002](../../06-adr/0002-separate-personal-data.md)）。
起動時に必須にすると、設定を持たない環境（CI・他人の手元）で
MCP 自体が立ち上がらなくなる。

**nil を許して、使うツールの中でエラーにする。**

```go
if d.Plan == nil {
	return weeklyActionsOut{}, fmt.Errorf(
		"計画の設定が読めていない。PHYSIQUE_CONFIG に config.json のパスを設定する")
}
```

エラーメッセージに**直し方**を書く。MCP のエラーは Claude が読んで
利用者に伝えるので、「設定が無い」だけでは次の行動が決まらない。

## 内部テストでツールの中身を検証する

```go
// 内部テストにしているのは、weeklyActions を MCP のセッションを張らずに呼ぶため
package mcpserver

func TestWeeklyActions_記録が無ければ記録を促す(t *testing.T) {
	d, _ := fixture(t, true)
	got, err := weeklyActions(t.Context(), d, weeklyActionsIn{AsOf: "2028-06-15"})
	...
}
```

`mcp.AddTool` に渡すクロージャを直接テストしようとすると、クライアント
セッションを張る必要が出る。**登録の薄い層と中身を分けて**、中身だけを
内部テスト（`package mcpserver`）から呼ぶ。

テストのためだけに関数を export しないで済むのが内部テストの利点。
`_test` パッケージを既定にするのは公開APIの使い勝手を確かめるためなので、
その目的が無いならこちらでよい。

## テストの日付は「実データと重ならない年」を選ぶ

手元の DB にはサンプルデータがコミットされている。`testdb.Begin` は
トランザクションで隔離するが、**コミット済みの行は見える**。

2026-09〜10 にサンプルがあるなら、テストは 2028 年で書く。
「記録が無いときの挙動」を確かめるテストが、手元でだけ落ちるのを防ぐ。

## 依存が nil ならツールごと登録しない

`Deps` の各フィールドは nil を許している。使う側（`cmd/mcp`）が全部を
渡すとは限らないため。書き込みツールではこうした。

```go
func registerMealTools(s *mcp.Server, d Deps) {
	if d.Meals == nil {
		return
	}
	mcp.AddTool(s, &mcp.Tool{Name: "log_meal", ...}, ...)
}
```

**nil チェックをハンドラの中に書かない。** 中でやると、ツール一覧には出るのに
呼ぶと必ず失敗する、という状態になる。LLM から見ると「あるはずのものが
動かない」で、原因を探って無駄なやり取りが増える。

登録しなければ一覧に出ないので、そもそも呼ばれない。

## `jsonschema` タグがそのまま LLM への説明になる

```go
type logMealIn struct {
	Date string `json:"date,omitempty" jsonschema:"日付 YYYY-MM-DD（JST）。省略時は今日"`
	Slot string `json:"slot,omitempty" jsonschema:"朝食/昼食/夕食/間食。省略可"`
}
```

go-sdk がこれを読んでツールのスキーマを作る。**取りうる値をここに書いておくと、
不正な値で呼ばれる回数が目に見えて減る。** enum をコードで持っていても、
タグに書かなければ LLM には見えない。

`Description` も同じ。「何ができるか」だけでなく**「やってはいけないこと」**を
書く方が効く。

```go
Description: "食事を1件記録する。…" +
	"**推定値をそのまま入れない。** 量が曖昧なときは qty に根拠を書き、" +
	"分からない栄養素は省く（省いた項目は null になり、未記録として扱われる）。",
```

## 書き込みのテストは「引き直して」確かめる

```go
got, err := logMeal(t.Context(), d, logMealIn{...})
// got だけ見ても、書き込みが起きた証明にならない
items, err := meals.List(t.Context(), &from, &to)
```

戻り値は引数を詰め替えただけでも作れてしまう。**別の経路で引いて初めて
DB に入ったことが分かる。**

弾くケースでも同じで、「エラーが返った」だけでなく**「行が増えていない」**を
見る。検証の前に一部だけ書いてしまう実装を、これが捕まえる。

## Description に書いた約束は、コードで守る

`log_meal` の入力にこう書いていた。

```go
Kcal *int `json:"kcal,omitempty" jsonschema:"カロリー。省くと PFC から計算される"`
```

**計算していなかった。** PFC から kcal を出す処理は HTTP のハンドラ側にあり、
MCP は `repository` を直接使うのでそこを通らない（[ADR-0010](../../06-adr/0010-mcp-over-analysis-ui.md)）。

LLM はこの文字列を読んで「kcal は省いてよい」と判断する。
**説明が嘘だと、エラーも出ないまま kcal の無い行が積まれる。**

Description と `jsonschema` タグは**仕様書ではなく約束**で、
読む相手が人ではなく LLM というだけ。書いたなら実装で守る。

MCP が API を通らない設計である以上、**ハンドラ側の加工は自動では効かない。**
同じ規則が要るなら、共有するか書き写すかを意識して決める。

## `Truncate(24 * time.Hour)` で「今日」を作らない

```go
// 壊れている
timeutil.Now().Truncate(24 * time.Hour)
```

`timeutil.Now()` は JST を返すが、`Truncate` は**ロケーションを見ない。**
エポックからの絶対時刻を切るので、JST では **9時** に丸まる。

```
2026-10-14 06:53 JST = 2026-10-13 21:53 UTC
          → Truncate(24h) → 2026-10-13 00:00 UTC = 2026-10-13 09:00 JST
```

**朝9時前に記録すると前日の行になる。** 筋トレ前の朝食が一番踏みやすい。

```go
// JST で年月日を取り出して組み直す
j := now.In(timeutil.JST)
time.Date(j.Year(), j.Month(), j.Day(), 0, 0, 0, 0, time.UTC)
```

### 返す Time のロケーションは UTC にする

上で `timeutil.JST` のまま返したら、既存のテストが落ちた。

`date` 列は**日付そのもの**で、時刻もタイムゾーンも持たない（ADR-0013）。
`+09:00` の深夜を渡すと UTC に直されて `15:00 前日` になり、**1日ずれる。**

**JST は「どの日か」を決めるためだけに使い、組み直した Time は UTC の深夜にする。**
`time.Parse("2006-01-02", s)` が返すのと同じ形に揃う。

## 書き込むツールには Annotations を付ける

```go
mcp.AddTool(s, &mcp.Tool{
	Name: "log_meal",
	Annotations: &mcp.ToolAnnotations{
		ReadOnlyHint:    false,
		DestructiveHint: ptr(false),   // 行を足すだけ
		IdempotentHint:  false,        // 2回呼ぶと2行入る
	},
```

このサーバは `log_meal` 以外すべて読み取り専用なので、**例外であることを
型で示しておく。** クライアントはこれを見て確認を挟める。

`DestructiveHint` と `IdempotentHint` が `*bool` なのは、
**「false」と「言っていない」を区別するため。** 既定値が同じでない。

## 外から見える道具は、実際にクライアントとして繋いで確かめる

**状況**: 食事の推定エージェント用のサーバ（`NewMealAgent`）は、**`log_meal` と `query` を
持たないこと**が安全の要になる（Web の成分表に指示が埋め込まれていても、記録や任意の SQL に
届かないようにするため）。これをテストしたい。

**判断**: `mcp.NewInMemoryTransports()` でサーバとクライアントを繋ぎ、`ListTools` の結果を見る。

```go
st, ct := mcp.NewInMemoryTransports()
srv.Connect(ctx, st, nil)
cs, _ := mcp.NewClient(&mcp.Implementation{Name: "test"}, nil).Connect(ctx, ct, nil)
res, _ := cs.ListTools(ctx, nil)
```

**理由**: 「登録する関数を呼んでいないこと」を見るテストは、登録の書き方を変えると空振りする。
クライアントから見える一覧なら、どう登録したかに依らない。

ついでに分かったこと: **`AddTool` は出力の型から JSON スキーマを作れないと panic する。**
`openapi_types.Date`（`time.Time` を埋め込んだ型）を出力に含めたら
`custom schema for embedded struct must have type "object"` で落ちた。
MCP の出力は自前の型に詰め替え、日付は文字列にする。
