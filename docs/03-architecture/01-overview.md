# アーキテクチャ

> 状態: 現行 / 最終確認日: 未確認（2026-11-28 に配置だけ移した）

## 全体構成

README の構成図は [SVG 原本](../images/architecture.svg) を編集し、リポジトリルートで `rsvg-convert --width 1920 --output docs/images/architecture.png docs/images/architecture.svg` を実行して PNG を再生成する。

ブランド図形は Simple Icons（プロジェクトは CC0-1.0）、汎用アイコンは Tabler Icons（MIT）から使用。[Simple Icons](https://github.com/simple-icons/simple-icons/tree/2c1ac9895a34a553093d2f814429006076b00832)、[Tabler Icons](https://github.com/tabler/tabler-icons/tree/v3.58.0)

Cloud Run には Google Cloud が技術資料向けに配布する公式アイコンを使用。商標は各権利者に帰属する。[Google Cloud Icon Library](https://cloud.google.com/icons)

```
┌──────────────────┐      ┌──────────────────┐
│   iOS (Swift)    │      │   Web (Next.js)  │
│                  │      │                  │
│  役割: 入力       │      │  役割: 分析      │
│  ・セット記録     │      │  ・週次レポート   │
│  ・食事記録       │      │  ・グラフ         │
│  ・周囲長/写真    │      │  ・計画管理       │
│  ・HealthKit連携  │      │                  │
│                  │      │                  │
│  SwiftData       │      │  Server          │
│  (オフライン優先) │      │  Components      │
└────────┬─────────┘      └────────┬─────────┘
         │                          │
         │  同期 (REST)             │  直接クエリ
         │                          │
         ▼                          ▼
    ┌────────────────────────────────────┐
    │   API (Go / Cloud Run)             │
    │   openapi.yaml から生成した         │
    │   サーバインターフェースを実装        │
    └────────────────┬───────────────────┘
                     │
         ┌───────────┴────────────┐
         ▼                        ▼
   ┌──────────┐            ┌─────────────┐
   │ Postgres │            │ Cloudflare  │
   │(Supabase)│            │ R2 (写真)    │
   │ 記録全般  │            │ 署名付きURL   │
   └────┬─────┘            └─────────────┘
        │
        │  CSV export（既存スキーマ互換）
        ▼
   ┌──────────────────────────┐
   │ reference/analysis/      │
   │ Phase 0 プロトタイプ(Python)│
   │ Go 移植の検証基準のみ      │
   └──────────────────────────┘
```

## 役割分担の原則

**役割は「汎用 / ジム特化」で分ける**（[ADR-0009](../06-adr/0009-web-first-with-input.md)、[ADR-0004](../06-adr/0004-ios-input-web-analysis.md) を置き換え）。

| | Web | iOS |
|---|---|---|
| 位置づけ | 汎用クライアント（入力も分析も） | ジムでの高速入力に特化 |
| 独自の価値 | 大画面での分析・計画管理・長文入力 | **入力速度・オフライン・HealthKit 連携** |

**開発は Web 先行。** 1人開発では反復の速さが完了時期を左右するため、基盤（スキーマ・API・認証・デプロイ）を最も検証しやすい環境で固める。iOS はその検証済み API に乗る。

## データフローと「正」の所在

| データ | 一次入力 | 正 |
|---|---|---|
| セット記録・食事記録 | iOS（オフライン） | ローカルDB → 同期後は Postgres |
| 体重・体脂肪率・歩数・睡眠 | **Apple Health（自動）** | Postgres |
| HRV・安静時心拍・深睡眠 | **Apple Watch（自動）** | Postgres |
| 周囲長・写真 | iOS（手入力） | Postgres / R2 |
| **分析ロジック** | — | **`api/internal/analytics`（Go）** |

**分析ロジックの正は Go（`api/internal/analytics`）に置く**（[ADR-0011](../06-adr/0011-go-analytics.md)）。API と MCP サーバーが同じパッケージを共有するため、分析ロジックが1箇所に集約され、DB アクセス層も1つで済む。

**Phase 0 の Python 実装は `reference/analysis/` に残す。** 目的は移植の検証で、**Go 実装の出力が同一データに対して一致することを受け入れ条件とする**。移植時のバグを検出する客観的な手段が他にないため。

## スキーマ駆動開発

**型の定義は `openapi.yaml` だけに置き、3言語すべてコード生成する**（[ADR-0007](../06-adr/0007-openapi-schema-driven.md)）。

```
openapi.yaml                        ← 唯一の正
    ├─ oapi-codegen             → api/  (Go: サーバインターフェース + 型)
    ├─ openapi-typescript       → web/  (TypeScript: 型)
    └─ swift-openapi-generator  → ios/  (Swift: クライアント)
```

Go・TypeScript・Swift で同じ構造を手書きすると必ず乖離し、**乖離は実行時エラーとしてしか現れない**（コンパイルは通ってしまう）。生成にすればこれが構造的に起きない。

**生成物はコミットし、CI で最新性を検証する。** 生成コマンドを実行して差分が出たら失敗させることで、生成忘れを防ぐ。

## オフライン戦略

ジムは電波環境が悪く、記録中の通信は前提にできない。

- **iOS はローカルDB（SwiftData）を正とし、バックグラウンドで同期する**
- **競合は Last Write Wins + 論理削除で解決する**（[ADR-0014](../06-adr/0014-sync-conflict-resolution.md)）
- 未同期件数を UI に表示し、同期状態を可視化する

### 競合が起きる経路

[ADR-0009](../06-adr/0009-web-first-with-input.md) で Web にも入力機能を付けたため、**入力経路が2つになった**。

```
1. ジムで iOS に記録（オフライン）
2. 帰宅後、Web で同じ日を修正
3. iOS が復帰して同期 ← 競合
```

**削除を物理削除にすると、オフライン側の古いレコードが復活する**（存在しないレコードは LWW の比較対象にならないため）。`deleted_at` を立てる論理削除にすることで、削除も1つの更新として時刻比較できる。

CRDT のような自動マージは**1ユーザーの個人アプリに対して過剰**なため採らない。競合を検知したらユーザーに通知し、自動マージはしない。

## 技術選定

主要な選定は以下。**バージョンを含む詳細は [技術選定](04-tech-stack.md)。**

| レイヤー | 選定 |
|---|---|
| API | **Go 1.27**（[ADR-0006](../06-adr/0006-go-backend.md)） |
| スキーマ | **OpenAPI + oapi-codegen**（[ADR-0007](../06-adr/0007-openapi-schema-driven.md)） |
| Web | **Next.js 16** / Node.js 24 LTS |
| iOS | **Swift 6.3 / SwiftUI / SwiftData**（Deployment Target: iOS 17+） |
| DB | **PostgreSQL 18**（Supabase・Supavisor 経由） |
| 写真 | **Cloudflare R2**（[ADR-0008](../06-adr/0008-r2-photo-storage.md)） |
| IaC | **Terraform**（[ADR-0012](../06-adr/0012-terraform.md)） |

**マネージドサービスを優先し、自前構築しない。** 個人プロジェクトで運用に払う時間の価値が低いため。詳細は [インフラ設計](03-infrastructure.md)。

## ディレクトリ構成

```
physique-analytics/
├── docs/                   ドキュメント（入口は docs/README.md）
│   ├── 00-onboarding.md    環境構築
│   ├── 02-requirements/    要件・分析ロジック
│   ├── 03-architecture/    構成・データモデル・インフラ・技術選定・MCP
│   ├── 04-development/     Go / Swift の学び
│   ├── 05-runbooks/        運用手順
│   ├── 06-adr/             設計判断の記録
│   └── 07-research/        検証・調査の記録
├── api/                    Go（Phase 1a で追加）
│   ├── cmd/server/         API サーバ
│   ├── cmd/mcp/            MCP サーバー
│   ├── internal/analytics/ 分析ロジックの正
│   ├── migrations/
│   └── gen/                openapi.yaml からの生成物
├── reference/analysis/     Phase 0 プロトタイプ（Python・検証基準）
├── openapi.yaml            API スキーマ（型の唯一の正）
├── ios/                    Swift（Phase 1）
├── web/                    Next.js（Phase 3）
├── data/sample/            デモ用データ（コミットする）
├── config.example.json     設定の雛形
└── private/                個人データ（.gitignore）
```

monorepo を採用している（[ADR-0001](../06-adr/0001-monorepo.md)）。スキーマ変更が DB・API・iOS・Web・分析を横断するため、1つの PR で全体像をレビューできることを優先した。

## CI/CD

| | 内容 |
|---|---|
| CI | GitHub Actions（public リポジトリのため無料・無制限） |
| api | golangci-lint + go test + **生成物の最新性検証** + スモークテスト |
| reference | ruff + mypy + pytest（**検証基準として機能させるため CI で回し続ける**） |
| ios | SwiftLint + xcodebuild test（Phase 1 で追加） |
| web | ESLint + tsc + vitest + build（Phase 3 で追加） |
| CD | Web: Vercel（Root Directory を `web/`）／ API: GitHub Actions → Cloud Run |
| 依存更新 | Dependabot（weekly） |

**スモークテストを入れているのは、個別の関数が正しくても全体の組み合わせが壊れるケースを検出するため。** 単体テストだけでは、レポート生成のパイプライン全体が通ることを保証できない。

## 実装状況

| | 状態 |
|---|---|
| 分析ロジック（Go） | 未着手（**Phase 1a**） |
| 分析ロジック（Python・検証基準） | **実装済み**（23テスト / ruff・mypy 通過） |
| データモデル定義 | 設計済み（[データモデル](02-data-model.md)） |
| API スキーマ（openapi.yaml） | 未着手（**Phase 1a の起点**） |
| API (Go) / DB / Web | 未着手（**Phase 1**） |
| iOS | 未着手（Phase 2） |
