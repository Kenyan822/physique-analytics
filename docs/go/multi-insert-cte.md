# 複数テーブルへの書き込みを1文にまとめる

食事の下書き（#375）で、下書き・写真・メッセージの3テーブルに書く処理と、
「下書きを閉じて meals に記録する」処理を書いたときに学んだこと。

## データ変更の CTE で、トランザクションを持ち回らずに原子的にする

**状況**: 下書きの作成は `meal_drafts` に1行、`meal_draft_photos` に N 行、
`meal_draft_messages` に0〜1行を書く。途中で落ちると「写真の無い下書き」が残る。

**判断**: `with ... insert ... returning` を連ねて1文にした。

```sql
with d as (
  insert into meal_drafts (date, at, place_candidates) values ($1, $2, $3)
  returning id
), p as (
  insert into meal_draft_photos (draft_id, position, object_key, mime_type, taken_at)
  select d.id, x.ord - 1, x.key, x.mime, x.taken
  from d, unnest($4::text[], $5::text[], $6::timestamptz[])
          with ordinality as x(key, mime, taken, ord)
), m as (
  insert into meal_draft_messages (draft_id, body)
  select d.id, $7 from d where $7 <> ''
)
select id from d
```

**理由**: 1文は1トランザクションなので、全部入るか何も入らないかのどちらかになる。
リポジトリは `DBTX`（`Query` / `QueryRow` / `Exec` だけのインターフェース）を受け取る作りで、
`Begin` を持たない。トランザクションのためにインターフェースを広げるより、SQL で閉じる方が
呼ぶ側も変わらない。

- `unnest` に配列を複数渡すと**同じ添字どうしが1行に並ぶ**。Go 側は「写真の配列」を
  列ごとの配列（`[]string`, `[]string`, `[]*time.Time`）に分けて渡す
- `with ordinality` で送った順の番号が取れる（1 始まり）
- **同じ文の中で、CTE が書いた行は後続の `select` から見えない。** 作った下書きを
  写真つきで読み直すのは、文が終わってから `Get` で行う

確定（`Confirm`）も同じ形にした。`update meal_drafts ... where status in (...) returning`
を CTE にし、その結果を `cross join` して `insert into meals`。
**状態が合わなければ CTE が0行になり、記録も入らない。** 「確認してから書く」の間に
別のリクエストが割り込む隙が無い。

## pgx は `[]byte` を bytea として送る

```go
payload, _ := json.Marshal(rows)
db.Query(ctx, `... jsonb_to_recordset($2::jsonb) ...`, id, payload)
// ERROR: invalid input syntax for type json (SQLSTATE 22P02)
```

`[]byte` は bytea として送られ、`::jsonb` へのキャストで中身が `\x7b22...` の16進表記になる。
**`string(payload)` で渡す**と text として送られ、jsonb に読める。

`json.Marshal` の戻り値をそのまま渡したくなるが、Postgres から見た型が違う。
