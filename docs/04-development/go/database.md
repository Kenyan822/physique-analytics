# データベース（pgx）

## `*pgxpool.Pool` を直接受けない

```go
// これだと テストで本物の DB しか使えない
func NewExercise(pool *pgxpool.Pool) *Exercise

// インターフェースにすると pgx.Tx も渡せる
func NewExercise(db DBTX) *Exercise
```

```go
// *pgxpool.Pool と pgx.Tx の両方が満たす
type DBTX interface {
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
}
```

**状況**: 3つのテストを `t.Parallel()` で走らせたら、件数のアサーションが +1 されて落ちた。
片方のテストが挿入した行を、もう片方が数えていた。

**判断**: `DBTX` を挟み、テストはトランザクション内で走らせて最後に Rollback する。

**理由**: 未コミットの変更は他のトランザクションから見えない。これで並行しても干渉しない。
`t.Cleanup` で `delete` を書く必要もなくなる。sqlc も同じ形のインターフェースを生成するので、
後で sqlc に移ってもこの構造のまま。

## `pgx.ErrNoRows` を上の層に漏らさない

```go
e, err := scanExercise(r.db.QueryRow(ctx, q, id))
if errors.Is(err, pgx.ErrNoRows) {
	return openapi.Exercise{}, fmt.Errorf("種目 %s: %w", id, ErrNotFound)
}
```

ハンドラが `pgx` を import しなくて済む。DB を差し替えたときの影響が repository で止まる。

`%w` で包むと `errors.Is(err, ErrNotFound)` が通る。`%v` にすると切れるので注意。

## `NULL` の可能性がある条件を SQL 側で表現する

```go
const q = `
	select ... from exercises
	where ($1::muscle_group is null or muscle_group = $1::muscle_group)
	  and ($2::boolean or deleted_at is null)`
```

Go 側で文字列を組み立てると、条件が増えるたびに分岐が増える。
`$1 is null or ...` の形にすれば、フィルタが無いときも同じクエリで済む。

**キャストが要る**理由: プレースホルダだけでは Postgres が型を決められない。
`$1::muscle_group` と書かないと `could not determine data type of parameter` になる。

## `Scan` の引数順は列の順と一致させる

```go
const exerciseColumns = `id, name, muscle_group, is_compound, default_rest_sec,
	created_at, updated_at, deleted_at`

err := r.Scan(&e.Id, &e.Name, &mg, &e.IsCompound, &e.DefaultRestSec,
	&e.CreatedAt, &e.UpdatedAt, &e.DeletedAt)
```

**列リストを定数にして使い回す。** `select *` にすると、マイグレーションで列が増えた瞬間に
`Scan` がずれる。定数にしておけば変更箇所が1つで済む。

型が合わないと**実行時**に落ちる（コンパイルでは分からない）。ここは repository の
テストで本物の DB に繋いで確かめる領域。

## `pgx.Row` と `pgx.Rows` を1つの関数で扱う

```go
// Scan さえできればよい
type row interface {
	Scan(dest ...any) error
}

func scanExercise(r row) (openapi.Exercise, error) { ... }
```

`QueryRow` は `pgx.Row`、`Query` のループは `pgx.Rows` を返すが、
必要なのは `Scan` だけ。最小のインターフェースを自分で定義すれば
1件取得と一覧で同じ関数を使える。

## timestamptz は UTC で返る

```go
e.CreatedAt = e.CreatedAt.In(timeutil.JST)
```

`timestamptz` は内部的に UTC で保持され、pgx も UTC の `time.Time` を返す。
アプリは JST 固定（ADR-0013）なので、scan した直後に変換する。

コンテナの `TZ` 環境変数に頼らない。distroless には tzdata が入っておらず、
`time.LoadLocation` が失敗する。`time.FixedZone` を使う。

## Supavisor（transaction mode）ではプリペアドステートメントを使わない

```go
pc.ConnConfig.DefaultQueryExecMode = pgx.QueryExecModeExec
```

pgx は既定（`QueryExecModeCacheStatement`）でプリペアドステートメントを
自動キャッシュするが、transaction mode のプーラーでは接続をまたげず
`prepared statement "stmt1" does not exist` で落ちる。

**低負荷では物理接続が1本しかないので再現しない。** アクセスが増えて
接続が散った瞬間に壊れる。詳細は `private/learning/postgres-connections.md`。

## 部分インデックスに対する upsert は `on conflict ... where` が要る

```sql
create unique index daily_metrics_date_unique on daily_metrics (date) where deleted_at is null;
```

```go
// 論理削除した行を除いた一意制約なので、where を書かないと
// 「一致する制約が無い」で落ちる
const q = `
	insert into daily_metrics (date, weight_kg) values ($1, $2)
	on conflict (date) where deleted_at is null do update set ...`
```

`on conflict (date)` だけでは、Postgres は「`date` 単独の一意制約」を探して
`there is no unique or exclusion constraint matching the ON CONFLICT specification`
を返す。**部分インデックスを狙うときは、インデックス定義と同じ `where` を書く。**

論理削除（ADR-0014）と upsert を併用すると必ずこの形になる。

## 「送らなかった項目は変えない」は SQL 側の `coalesce` で表す

```go
type DailyInput struct {
	Date     openapi_types.Date
	WeightKg *float32   // nil は「変更しない」
	Kcal     *int
}
```

```sql
on conflict (date) where deleted_at is null do update set
	weight_kg = coalesce(excluded.weight_kg, daily_metrics.weight_kg),
	kcal      = coalesce(excluded.kcal, daily_metrics.kcal)
```

`do update set weight_kg = excluded.weight_kg` にすると、送らなかった項目が
null で潰れる。朝に体重だけ入れて夜に食事を入れると、体重が消える。

**Go 側で「absent」と「null」を区別しようとしない。** `omitempty` の付いた
`*T` はどちらも nil になり、JSON に key があったかは復元できない
（区別するには生の `json.RawMessage` を持つか `**T` にする必要がある）。
そこまでするより、**null を「変更しない」と定義して仕様に書く**方が単純で、
消したい場合は DELETE を用意すれば足りる。

## `openapi_types.Date` は `time.Time` の埋め込み

```go
d.Date.Format("2006-01-02")   // ○ 埋め込みのメソッドがそのまま使える
d.Date.Time.Format(...)       // × staticcheck QF1008 が出る

row.Scan(&d.Date.Time)        // ○ Scan は埋め込みフィールドを直接渡す
```

メソッド呼び出しは埋め込みのプロモーションで解決されるので `.Time` は要らない。
一方 `Scan` はポインタで書き込むため、`&d.Date` では `sql.Scanner` の実装が
無く失敗する。**読むときは省略、書くときは `.Time` を明示**と覚える。

## `min` / `max` は組み込み関数なので引数名に使わない

```go
func checkInt(v *int, lo, hi int) string   // ○
func checkInt(v *int, min, max int) string // × revive: redefines-builtin-id
```

Go 1.21 で `min` / `max` が組み込みになった。シャドウしてもコンパイルは
通るが、同じ関数の中で組み込みの `min` が呼べなくなる。lint が止める。

## `distinct on` は並べ替えの自由が無い

```sql
select distinct on (m.name)
    m.name, c.cnt, m.date, m.kcal
from meals m
join (select name, count(*) as cnt from meals group by name) c on c.name = m.name
order by m.name, m.date desc      -- ← 先頭は distinct on の式と一致必須
```

Postgres の `distinct on (x)` は「x ごとに最初の1行」を取るが、
**`order by` の先頭が x でなければならない**。`order by cnt desc` は書けない。

「名前ごとの最新行を、件数の多い順に」は1つの SQL では素直に書けないので、
`distinct on` で最新行を取ってから **Go 側で並べ替えた**。行数が
100件程度に収束する前提（食べるものは収束する）なので、これで足りる。

## `check` 制約はハンドラ側にも同じ範囲を書く

```sql
kcal integer check (kcal >= 0 and kcal <= 10000)
```

DB だけに任せると、範囲外の入力が SQLSTATE 23514 として返り、
アプリからは 500 に見える。**何が悪いかが利用者に返らない。**

二重に書くことになるが、DB 側は「壊れたデータが入らない」ための最後の砦、
アプリ側は「何を直せばいいか返す」ためのものと割り切る。
移行のときに両方直す必要があるので、マイグレーション番号をコメントに残す。

## `numeric(p,s)` の s は小数の桁数。足りないと黙って丸まる

```sql
cut_fat_g_per_kg numeric(3,1)   -- × 0.85 が 0.9 になる
cut_fat_g_per_kg numeric(4,2)   -- ○
```

エラーにならず**丸めて通る**ので、気づくのは値がずれたときになる。
実際に脂質 0.85g/kg が 0.9 になり、体重72kg で 61.2g が 64.8g、
炭水化物の残余も 8g ずれた（Python のリファレンスと突き合わせて発覚）。

`numeric(p,s)` の p は全体の桁数、s は小数部の桁数。
**入れる値の最小の刻みを見て s を決める。** 体重あたりの係数は 0.05 刻みで
入るので s=2 が要る。

## 単一行のテーブルは `boolean primary key check (id)` で縛る

```sql
create table profile (
  id boolean primary key default true check (id),
  height_cm numeric(4,1)
);
```

1ユーザー前提の設定テーブルで、行が増えると「どれが正か」が曖昧になる。
`id` が true しか取れないので、主キー制約で2行目が入らない。

`insert ... on conflict (id) do update` がそのまま upsert になるのも利点。
複数ユーザーに広げるときは `user_id` を足して主キーを変える。

## t.Parallel() と接続プールの枯渇

DB を使うテストが CI でだけ落ちた。

```
--- FAIL: TestCreateMeal_記録して一覧で引ける (10.01s)
    トランザクションを開始できない: context deadline exceeded
```

**`p.Begin(ctx)` の10秒超過は接続待ち。** BEGIN 自体はロックを待たないので、
「ロック競合で遅い」ではなく**プールから接続を取れていない**。

### なぜ -parallel と同数では足りないのか

各テストは `Begin` から `t.Cleanup` の `Rollback` まで接続を握る。ところが
**Go は本体が終わった時点で次の並列テストを始める。Cleanup はその後**。

```
テストA: [Begin ────── 本体終了 ─ Cleanup(Rollback)]
テストB:                    [Begin ────────────────]
                             ↑ ここでAはまだ接続を握っている
```

つまり**同時に接続を握るテスト数が `-parallel` を超える**。`pgxpool` の既定は
`max(4, CPU数)` なので、CPU の少ない runner では4本しかなく、そこで詰まる。

手元（10コア → 10本）では出ず、CI（2〜4コア → 4本）でだけ出る。

### 直し方

```go
cfg, err := pgxpool.ParseConfig(dsn)
if err != nil { ... }
cfg.MaxConns = maxConns()          // 並列数に依存しない余裕を持たせる（int32）
p, err := pgxpool.NewWithConfig(ctx, cfg)
```

`pgxpool.New(ctx, dsn)` は設定を触れない。**`ParseConfig` → 書き換え →
`NewWithConfig`** が設定を変える手順。DSN に `pool_max_conns=4` が書いてあっても
`cfg.MaxConns` の代入が勝つ（再現テストで確認した）。

`MaxConns` は `int32`。`int32(runtime.GOMAXPROCS(0))` と書くと gosec の
**G115（integer overflow conversion）** で lint が落ちる。段階で返す形にして
変換自体をなくした。

**判断**: `-parallel` を絞る手もあるが、テストが増えるたびに遅くなる。
接続は安いので、上限を上げる方を選んだ。Postgres の `max_connections`（既定100）を
食い潰さないよう上限は 80 で止める。

## 「条件に当たる行がある群」ごと落とすのは `having ... filter`

ざっくり入力（`source: rough`）がある日は、その日の摂取を**まるごと**
集計から外したかった。rough の行だけ `where` で抜くと、同じ日の手入力との
合計が1日分に足りず、平均が低く出る。

```sql
select date, sum(kcal)::float8
from meals
where deleted_at is null and date between $1 and $2
group by date
having count(*) filter (where source = 'rough') = 0
```

`filter (where ...)` は集約関数に付く条件。`count(*) filter (...)` で
「群の中で条件に当たる行数」が取れるので、`having` で 0 と比べると
**1行でも当たる群を落とせる**。

`where` との違いは評価の順。`where` は group by の前なので行を間引くだけ、
`having` は group by の後なので群ごと落とせる。

## 複数テーブルから日付の系列を作るときは `union` を土台にする

日次の系列を `daily_metrics` から select していたので、**食事だけ記録した日が
行ごと落ちていた**。体重を測らなかった日は `daily_metrics` に行が無い。

```sql
with intake as (
    select date, sum(kcal)::float8 as kcal from meals ... group by date
),
days as (
    select date from daily_metrics where ...
    union                                      -- union all ではない。重複を潰す
    select date from intake
)
select d.date, m.weight_kg, i.kcal
from days d
left join daily_metrics m on m.date = d.date and m.deleted_at is null
left join intake i on i.date = d.date
order by d.date
```

**`union all` にしない。** 両方に日付があると2行返り、同じ日が系列に重複する。
`union` は重複を潰すぶん遅いが、日付の集合は高々数百件なので問題にならない。

**論理削除の条件は `on` 側に置く。** `where m.deleted_at is null` と書くと
left join で null になった行まで落ちて、`inner join` と同じになる。

## 列の値で範囲が変わる制約は `check (case when … end)` で1本にする

**状況**: 補助（アシスト懸垂）を負の `weight_kg` で入れることにした（#405）。
負を許すのは `bodyweight` が立っているときだけで、それ以外は今までどおり 0 以上。

**判断**: 古い `check (weight_kg >= 0)` を落として、条件つきの1本に張り替えた。

```sql
alter table workout_sets drop constraint workout_sets_weight_kg_check;
alter table workout_sets add constraint workout_sets_weight_kg_check check (
  case when bodyweight then weight_kg >= -200 else weight_kg >= 0 end
);
```

**理由**:

- 列制約（`weight_kg numeric check (...)`）の名前は Postgres が `<表>_<列>_check` と
  自動で付ける。**推測で drop しない。** `pg_constraint` で確かめてから書く
  （`select conname, pg_get_constraintdef(oid) from pg_constraint where conrelid = 'workout_sets'::regclass`）
- 同じ名前で張り直すと、422 の応答に出る制約名（[constraint-violation.md](constraint-violation.md)）が変わらない
- `bodyweight` が `not null` なので `case` が null を返す道は無い。null になりうる列なら
  `check` は null を「違反ではない」と扱うので、すり抜ける

**down は負の行があると失敗する。** 0 に丸めて通すと「補助だった」事実が消え、
挙上重量が体重ぶんまで膨らむ。黙って直すより、失敗させて人に判断させる方を選んだ。

ハンドラの `validateSet` にも同じ範囲を書く（上の「`check` 制約はハンドラ側にも同じ範囲を書く」）。

## `greatest(x, 0)` は null を無視する

トン数で「負荷が 0 以下のセットは 0 にする」を `greatest(負荷, 0)` で書いた（#405）。

```sql
select greatest(null, 0);  -- 0（null ではない）
```

Postgres の `greatest` / `least` は **null を無視する**（MySQL は null を返す）。
体重が分からず負荷が null の行も 0 になる。

ここでは `sum` のあと `coalesce(…, 0)` していたので結果は同じだが、
**「分からない」と「0」を分けたい集計では使えない**。そのときは
`case when x > 0 then x end` と書く。

## `now()` はトランザクションの開始時刻を返す

相談のメッセージを `order by created_at` で並べたら、テストで順序が入れ替わった（#423）。

```sql
begin;
select now(), clock_timestamp();  -- 12:00:00.000 / 12:00:00.000
-- ... 何か処理 ...
select now(), clock_timestamp();  -- 12:00:00.000 / 12:00:00.130
commit;
```

**`now()`（= `current_timestamp`）はトランザクション内で同じ値を返す。**
テストは `testdb.Begin(t)` で 1 トランザクションに包むので、続けて入れた行が全部同じ時刻になり、
並び順が決まらない。本番はリクエストごとに別トランザクションなので出ないが、
1 リクエストで複数行入れる処理なら本番でも起きる。

**判断**: 並び順に使う列だけ `default clock_timestamp()` にした。
`clock_timestamp()` は呼ぶたびに実時刻を返す。
「いつ更新したか」のように**同じ操作の行は同じ時刻であってほしい**列は `now()` のままでよい。

## jsonb は書いた文字列をそのまま返さない

```sql
select '{"proteinG":40}'::jsonb::text;  -- {"proteinG": 40}
```

jsonb は解析した形で持つので、空白・キーの順序・重複キーは保存されない（`json` 型は文字列のまま持つ）。
**テストで `strings.Contains` を使って中身を確かめると、空白の違いで落ちる。** 構造体に `Unmarshal` してから比べる。
