# API を前のリビジョンに戻す

> 状態: 現行 / 最終確認日: 未確認（2026-11-28 にインフラ設計から切り出した） / 根拠: `.github/workflows/deploy-api.yml`

Cloud Run は**リビジョンごとにトラフィックを切り替えられる**。再デプロイではないので数秒で戻せる。

```bash
gcloud run revisions list --service physique-api --region asia-northeast1
gcloud run services update-traffic physique-api \
  --region asia-northeast1 --to-revisions <REVISION>=100
```

## 戻せないもの

**スキーマは戻らない。** マイグレーションはデプロイの前段で自動適用される（[ADR-0016](../06-adr/0016-auto-migrate-on-deploy.md)）。
コードだけ戻すと「新しいスキーマ + 古いコード」になるので、マイグレーションは足すだけ（expand/contract）にしてある。
列を落とす・名前を変えるマイグレーションを含むデプロイは、コードを戻しても直らない。

## 戻したあと

直す変更を main に入れてデプロイしたら、**トラフィックを最新のリビジョンに戻す。**
特定のリビジョンに固定したままだと、新しいリビジョンに流れない可能性がある（未確認。戻す操作は害が無いので毎回行う）。

```bash
gcloud run services update-traffic physique-api --region asia-northeast1 --to-latest
```
