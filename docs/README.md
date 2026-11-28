# docs の入口

> 状態: 現行 / 最終確認日: 2026-11-28 / 根拠: docs/ 配下の構成

このリポジトリのドキュメントの索引と、書き方の約束。初めて来た人は「最初に読む 4 本」から読む。

## 最初に読む 4 本

1. [README](../README.md) — 何のためのプロジェクトか、全体像
2. [要件定義](./02-requirements/01-overview.md) — 機能要件（ID つき）と段階的なリリース
3. [アーキテクチャ](./03-architecture/01-overview.md) — 構成要素とデータの流れ
4. [開発の作法](../CONTRIBUTING.md) — ブランチ、コミット、PR

## 文書の種類

| 種類 | 置き場所 | 性質 |
|---|---|---|
| 現行の姿 | `00`〜`05` | 日付を付けず、常に今の状態に保つ。先頭に状態と根拠を書く |
| 判断 | `06-adr/` | 番号付きで 1 判断 1 ファイル。変えるときは新しい判断で置き換える |
| 記録 | `07-research/` | 日付付きで、書いた後は書き換えない。訂正は新しい記録で行う。切れたリンクを今ある文書へ直すことだけは、その文書の中で行ってよい |

## 目次

| フォルダ | 内容 |
|---|---|
| [`00-onboarding.md`](./00-onboarding.md) | 外部サービスの作成手順（Supabase / GCP / 各種 SaaS） |
| [`02-requirements/`](./02-requirements/) | 要件: [概要](./02-requirements/01-overview.md)、[分析ロジック](./02-requirements/02-analytics-rules.md)（TDEE 推定・e1RM・停滞検知の手法と閾値） |
| [`03-architecture/`](./03-architecture/) | 設計: [全体像](./03-architecture/01-overview.md)、[データモデル](./03-architecture/02-data-model.md)、[インフラ](./03-architecture/03-infrastructure.md)、[技術選定](./03-architecture/04-tech-stack.md)、[MCP](./03-architecture/05-mcp.md) |
| [`04-development/`](./04-development/) | 開発の学び: [Go](./04-development/go/README.md)、[Swift / iOS](./04-development/swift/README.md)（このプロジェクトは学習を兼ねる） |
| [`05-runbooks/`](./05-runbooks/) | 手順書: [API を前のリビジョンに戻す](./05-runbooks/01-rollback-api.md)、[食事の推定ジョブを準備する](./05-runbooks/02-setup-meal-agent.md) |
| [`06-adr/`](./06-adr/README.md) | 設計判断の記録（なぜそう決めたか）。新しく書くときは [テンプレート](./06-adr/_template.md) |
| [`07-research/`](./07-research/) | 検証・調査の記録 |

`01-domain/`（用語・業務の流れ）と `08-meetings/`（打合せ）は、中身ができたときに作る。

## 書き方の約束

- フォルダ名・ファイル名は英語の kebab-case にし、本文は日本語で書く。現行の文書は読む順に 2 桁の番号を付ける。日付で並ぶ記録は日付だけにする（`YYYY-MM-DD-kebab-case.md`）。
- **個人の実数値を書かない。** 身長・体重・体脂肪率・挙上重量は `private/` に置く（[ADR-0002](./06-adr/0002-separate-personal-data.md)）。例は `config.example.json` の値を使う。
- 人の名前を書かない。役割で書く。
- 会話を写さない。決めたことと理由を地の文で書き、出所は「PM の決定（日付）」の形にする。
- 設計判断は `06-adr/` に「何を」だけでなく「なぜ」を書く。
- 現行の文書は、コードやスキーマを変えた PR と同じ PR で更新する。
- Go / Swift を書いたら、学んだことを `04-development/go/`・`04-development/swift/` に残す（[CLAUDE.md](../CLAUDE.md)）。
- ファイルは、中身が書けるときに作る。空の見出しやプレースホルダーは作らない。

## 先頭の状態の行について

2026-11-28 に構成を移したとき、各文書の中身が今の実装と合っているかは確かめていない。
そのため現行の文書と ADR の `最終確認日` は「未確認」にしてある。中身を確かめた文書から日付に置き換える。
