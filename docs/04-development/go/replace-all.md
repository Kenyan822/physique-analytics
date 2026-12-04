# 全置換（PUT）を1文の SQL で書く

## トランザクションを持てない層で「消して入れる」をどう原子的にするか

**状況**: その日の種目リスト（`session_exercises`）を、並び順ごと全置換する PUT を書いた。
素直に書くと `delete` → `insert` の2文になる。ところが `repository` の `DBTX` には
`Begin` が無く、2文の間で失敗するとリストが空になる。

**判断**: データ変更 CTE（`with ... as (insert ... on conflict do update)`）に `delete` を
つなげ、**1文**にした。

```go
const qw = `
	with upsert as (
		insert into session_exercises (session_id, exercise_id, item_order)
		select $1, t.id, t.ord
		from unnest($2::uuid[]) with ordinality as t(id, ord)
		on conflict (session_id, exercise_id) do update set item_order = excluded.item_order
	)
	delete from session_exercises
	where session_id = $1 and exercise_id <> all($2::uuid[])`
```

**理由**: Postgres は1文なら原子的に実行する。`unnest ... with ordinality` が配列の添字を
そのまま `item_order` にしてくれるので、Go 側でループして `insert` を N 回投げずに済む
（N+1 にならない）。トランザクションを引き回す設計に変える前に、1文で足りないかを先に見る。

## `[]uuid.UUID` を `any($1)` に渡さない。空でも nil にしない

```go
list := make([]string, 0, len(ids)) // nil にしない
for _, id := range ids {
	list = append(list, id.String())
}
rows, err := r.db.Query(ctx, q, sessionID, list) // ... exercise_id <> all($2::uuid[])
```

- 本番は `QueryExecModeExec`（Supavisor の transaction mode でプリペアドが使えない）。
  pgx が要素の型をサーバに問い合わせられないので、**`[]string` を渡して SQL 側で
  `::uuid[]` にキャスト**する。
- **nil のスライスは NULL になる。** `x <> all(NULL)` は NULL（偽扱い）なので、
  「全部外す」のつもりが**何も消えない／何も弾けない**。`make([]string, 0, n)` で空配列にする。
  Python の `[]` と `None` の違いに近いが、Go は nil スライスが普通に `len == 0` で動くため
  気づきにくい。

## 空配列と「キーが無い」を区別する

**状況**: `{"exerciseIds": []}`（全部外す）と `{}`（送り忘れ）を分けたかった。

**判断**: 生成された型は `ExerciseIds []uuid.UUID`。JSON に配列があれば空でも **非 nil**、
キーが無ければ **nil** にデコードされる。`req.Body.ExerciseIds == nil` で送り忘れだけを 422 にした。

**理由**: `len(x) == 0` で判定すると両者が同じになる。Go の `encoding/json` は
`[]` を `[]T{}`（非 nil・長さ0）にデコードするので、nil との区別が付く。
逆に**レスポンス側**は nil を `null` で出してしまうので、`[]openapi.SessionExercise{}` で
初期化して `[]` を返す（クライアントが「行が0件」を `null` と取り違えない）。

## 外部キー違反を 500 にしない

存在しない種目 ID をそのまま `insert` すると FK 違反で 500 になる。「送った内容が仕様に合わない」は
422 なので、**書く前に `count(*)` で数えて**、合わなければ `ErrInvalid` を返す。
repository は HTTP を知らないので、`errors.Is(err, repository.ErrInvalid)` をハンドラが 422 に写す
（`ErrNotFound` → 404 と同じ作り）。

## 自然キーを主キーから外すときは、子に複合外部キーを張る

**状況**: 同じ日に同じ種目を2行並べられるようにした（#406）。`session_exercises` の主キー
`(session_id, exercise_id)` をやめて `id` にし、セットに `session_exercise_id` を足した。

**判断**: 単独の外部キーではなく、複合外部キーにした。

```sql
alter table session_exercises
  add constraint session_exercises_id_session_exercise_key unique (id, session_id, exercise_id);

alter table workout_sets
  add constraint workout_sets_session_exercise_fkey
  foreign key (session_exercise_id, session_id, exercise_id)
  references session_exercises (id, session_id, exercise_id)
  on delete set null (session_exercise_id);
```

**理由**:

- `session_exercise_id` だけを参照すると、**別の日の塊や、ベンチのセットがスクワットの塊に入る**のを
  DB が止めない。セット側も `session_id` と `exercise_id` を持っているので、3列で参照させれば
  「同じセッション・同じ種目の塊」しか指せなくなる。参照先には3列の `unique` が要る（`id` が主キーでも）
- `session_exercise_id` が null の行は検査されない（既定の `match simple`）。塊を持たないセットを許せる
- **`on delete set null (列)` は Postgres 15 から。** 列を書かないと3列とも null にしようとし、
  `session_id` の `not null` で失敗する。本番も手元も 17 なので使えた

## 同じ文の CTE で作った行を、外部キーで指せる

全置換を1文にしているので（上の節）、塊を作る `insert` と、塊の無いセットをその塊に埋める
`update` が同じ文に入る。

```sql
with items as (...),
upsert as (insert into session_exercises ... on conflict (id) do update ...),
removed as (delete from session_exercises where ... id <> all($2::uuid[]))
update workout_sets s set session_exercise_id = (select i.id from items i ...) ...
```

CTE の各文は**同じスナップショット**を見るので、`update` からは `upsert` が入れた行は見えない。
それでも外部キーは通る。**外部キーの検査（RI トリガ）は文の終わりに走る**ので、その時点では
塊ができている。見えないのは `select` で引いた場合で、ここでは id を `items`（入力）から取っているので困らない。

Go の側は、id を**サーバで先に振る**（`uuid.New()`）。`gen_random_uuid()` に任せると、
同じ文の中で「今作った塊の id」を `update` に渡す手段が無い。
