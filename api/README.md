# api

physique-analytics の API サーバ（Go）。

型は [`../openapi.yaml`](../openapi.yaml) が唯一の正で、このディレクトリの `gen/` はそこからの生成物
（[ADR-0007](../docs/06-adr/0007-openapi-schema-driven.md)）。**手で型を書かない。**

## 構成

| | |
|---|---|
| `cmd/server/` | API サーバ。設定読み込みと配線だけ |
| `cmd/mcp/` | MCP サーバ（stdio） |
| `internal/config/` | 環境変数 → 設定 |
| `internal/database/` | Postgres 接続（pgxpool） |
| `internal/handler/` | `openapi.StrictServerInterface` の実装 |
| `internal/timeutil/` | JST 固定（[ADR-0013](../docs/06-adr/0013-timezone-jst.md)） |
| `internal/analytics/` | 分析ロジック（[ADR-0011](../docs/06-adr/0011-go-analytics.md)）。純粋関数だけ |
| `internal/csvio/` | CSV の読み書き。`data/sample/*.csv` とスキーマを一致させる |
| `internal/auth/` | Supabase の JWT 検証（ES256 / JWKS） |
| `internal/mcpserver/` | MCP のツール（[ADR-0010](../docs/06-adr/0010-mcp-over-analysis-ui.md)） |
| `gen/openapi/` | openapi.yaml からの生成物。編集しない |
| `migrations/` | golang-migrate の SQL |

## 動かす

```bash
docker compose up -d                      # リポジトリルートで Postgres を起動
docker compose run --rm migrate up        # マイグレーション適用

cd api
DATABASE_URL='postgres://physique:dev@localhost:5432/physique?sslmode=disable' \
  AUTH_DISABLED=true go run ./cmd/server
curl -s localhost:8080/health
```

本番と同じイメージで確認するなら `docker compose --profile full up api`。

## 環境変数

| 変数 | 既定 | 内容 |
|---|---|---|
| `DATABASE_URL` | （必須） | Postgres の接続文字列。本番は Supavisor（port 6543） |
| `PORT` | `8080` | Cloud Run が注入する |
| `DATABASE_MAX_CONNS` | `5` | 1インスタンスが張る接続数の上限 |
| `SUPABASE_JWKS_URL` | （必須） | JWT 検証用の公開鍵。`https://<ref>.supabase.co/auth/v1/.well-known/jwks.json` |
| `ALLOWED_USER_IDS` | 空 | 通す `auth.users.id`（カンマ区切り）。**空だと `/health` 以外すべて 401**（[docs/03-architecture/03-infrastructure.md §8.1](../docs/03-architecture/03-infrastructure.md)） |
| `AUTH_DISABLED` | `false` | `true` で認証を切る。**ローカル開発専用** |

## コード生成

```bash
go generate ./...
```

`openapi.yaml` を変えたら必ず実行してコミットする。CI が最新性を検証する。

## 実装状況

`/health` / `exercises` / `workout-sessions` / `workout-sets` / `last-performance` /
`templates` / `sync`（pull / push）/ `export/csv` / `import/csv`。
**openapi.yaml の24操作すべてを実装済み。** 仕様に操作を足すと `Server` が
`StrictServerInterface` を満たさなくなりビルドが落ちるので、追随漏れはコンパイル時に分かる。
`openapi.yaml` に操作を足すと `Server` がインターフェースを満たさなくなりビルドが落ちるので、
仕様と実装のずれはコンパイル時に分かる。

## MCP サーバ

Claude Code から分析するためのサーバ（[ADR-0010](../docs/06-adr/0010-mcp-over-analysis-ui.md)）。
手元で動かし、DB を直接読む。

```bash
# /tmp に置かない。再起動で消えて次のセッションで繋がらなくなる
cd api && go build -o ~/.local/bin/physique-mcp ./cmd/mcp

claude mcp add physique -s user \
  -e DATABASE_URL='postgres://physique:dev@localhost:5432/physique?sslmode=disable' \
  -- ~/.local/bin/physique-mcp
```

登録後はセッションを再起動する（MCP は起動時にしか接続されない）。

| ツール | 内容 |
|---|---|
| `list_exercises` | 種目マスタ。返る ID が他のツールの引数になる |
| `list_workout_sessions` | 期間指定でトレーニング記録 |
| `weekly_volume` | 部位別の週間セット数 + MEV/MRV 判定 |
| `exercise_progress` | 種目の推定1RM の推移と傾き |
| `correlations` | 個人の反応を見る相関分析（要件 A-12） |
| `weekly_report` | 週次レポートを Markdown で（要件 A-13） |
| `weekly_actions` | **今週のアクション**（要件 A-08）。最終成果物 |
| `query` | **読み取り専用の SQL**。事前に定義できない分析用 |

使い方は [docs/03-architecture/05-mcp.md](../docs/03-architecture/05-mcp.md)、実装の記録は [docs/04-development/go/mcp.md](../docs/04-development/go/mcp.md)。
