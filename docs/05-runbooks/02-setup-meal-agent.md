# 食事の推定ジョブを準備する

> 状態: 現行 / 最終確認日: 未確認（2026-11-28 に書いた。本番でまだ通していない） / 根拠: `.github/workflows/deploy-api.yml`、`api/Dockerfile.mealagent`

[ADR-0019](../06-adr/0019-meal-agent.md) の推定ジョブ（Cloud Run Jobs の `physique-meal-agent`）を本番で動かすための手順。
構成は [インフラ設計](../03-architecture/03-infrastructure.md) の「食事の推定ジョブ」。

`deploy-api` を流す前に「初回だけ要る準備」を済ませる。**どれもシークレットの値をリポジトリに書かない。**

## 初回だけ要る準備

**秘密情報は別のターミナルで入れる。** Claude Code のセッションで `!` を使うと、値が会話の記録に残る。
`read -rs` は貼り付けた値を画面に出さず、シェルの履歴にも残さない。

```bash
P=<GCP_PROJECT_ID>; R=asia-northeast1

# 1. R2 のアクセスキー（Cloudflare のダッシュボードで、バケットに限定した Object Read & Write の
#    R2 API トークンを作る）
read -rs AK; printf '%s' "$AK" | gcloud secrets create r2-access-key-id     --data-file=- --project=$P
read -rs SK; printf '%s' "$SK" | gcloud secrets create r2-secret-access-key --data-file=- --project=$P
unset AK SK

# 2. Claude Code の長期トークン（手元で対話して発行する。sk-ant- で始まる）
claude setup-token
read -rs TOKEN; printf '%s' "$TOKEN" | gcloud secrets create claude-code-oauth-token --data-file=- --project=$P
unset TOKEN

# 3. 通知（Pushover）。ユーザーキーは pushover.net の右上、トークンは pushover.net/apps/build で作る。
#    値をコピーしてから実行する（ターミナルに貼らない）
pbpaste | tr -d ' \r\n' | gcloud secrets create pushover-user  --data-file=- --project=$P
pbpaste | tr -d ' \r\n' | gcloud secrets create pushover-token --data-file=- --project=$P

# 4. ジョブの実行用サービスアカウント。読めるシークレットを絞る
gcloud iam service-accounts create physique-meal-agent --project=$P
for s in supabase-pooler-url r2-access-key-id r2-secret-access-key claude-code-oauth-token pushover-user pushover-token; do
  gcloud secrets add-iam-policy-binding $s --project=$P \
    --member=serviceAccount:physique-meal-agent@$P.iam.gserviceaccount.com \
    --role=roles/secretmanager.secretAccessor
done

# 5. API の実行用サービスアカウントに R2 のシークレットを読ませる
for s in r2-access-key-id r2-secret-access-key; do
  gcloud secrets add-iam-policy-binding $s --project=$P \
    --member=serviceAccount:physique-api-runtime@$P.iam.gserviceaccount.com \
    --role=roles/secretmanager.secretAccessor
done

# 6. GitHub Secrets（値はシークレットではないが、他の設定と同じ置き場にそろえる）
gh secret set R2_ACCOUNT_ID --body '<account id>'
gh secret set R2_BUCKET     --body '<bucket>'
```

デプロイ用のサービスアカウント（`github-deployer`）は、プロジェクト全体に `roles/run.admin` と
`roles/iam.serviceAccountUser` を持っているので、ジョブの作成と実行用サービスアカウントの指定に追加の権限は要らない
（2026-11-28 に確認）。

`deploy-api` が一度通ってジョブができたら、API がジョブを起動できるようにする。
**ジョブ単位で付ける**（プロジェクト全体に付けない）。

```bash
gcloud run jobs add-iam-policy-binding physique-meal-agent --region=$R --project=$P \
  --member=serviceAccount:physique-api-runtime@$P.iam.gserviceaccount.com \
  --role=roles/run.invoker
```

## 通知を受け取る

提案ができたら・推定に失敗したら、[Pushover](https://pushover.net) に届く。iPhone に Pushover を入れてログインしておく
（30 日の試用のあと、買い切り）。

**通知の本文に食事の中身（品名・kcal・店）は載せない。** 外部のサービスを経由するため。

**ntfy の公開サーバは使わない。** 送信元の IP ごとに 1 日 250 通の上限があり、Cloud Run の外向きの IP は
他の利用者と共有なので、使い切られて届かなかった。無料のアカウントのトークンを付けても、数え方は IP ごとのまま
だった（2026-11-28 に `/v1/account` で確認）。

## トークンの更新

`claude setup-token` のトークンには期限がある。切れるとジョブが失敗し、下書きは `failed` になる
（エラー文に認証の失敗が出る）。発行し直して新しいバージョンを足す。

```bash
claude setup-token
read -rs TOKEN; printf '%s' "$TOKEN" | gcloud secrets versions add claude-code-oauth-token --data-file=- --project=$P
unset TOKEN
```

**`'<token>'` のような説明用の文字列をそのまま貼らない。** 一度それで保存してしまい、
ジョブが認証に失敗する状態を作った（2026-11-28）。入れたら値を出さずに長さと先頭だけ確かめる。

```bash
v=$(gcloud secrets versions access latest --secret=claude-code-oauth-token --project=$P)
echo "${#v} 文字"; case "$v" in sk-ant-*) echo "sk-ant- で始まる";; esac; unset v
```

ジョブは `:latest` を読むので、再デプロイは要らない。
