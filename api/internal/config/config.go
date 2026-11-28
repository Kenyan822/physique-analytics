// Package config は環境変数から起動設定を読む。
package config

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
)

// Config は API サーバの起動設定。
type Config struct {
	// Port は待ち受けポート。Cloud Run は PORT を注入してくるので固定値にはできない。
	Port int

	// DatabaseURL は Postgres の接続文字列。Supabase では Supavisor を指す（port 6543）。
	DatabaseURL string

	// DatabaseMaxConns は1インスタンスが張る接続数の上限。
	// Cloud Run のインスタンス数 × この値が Supavisor の上限を超えないようにする。
	DatabaseMaxConns int32

	// SupabaseJWKSURL は JWT の検証に使う公開鍵の取得先。
	// https://<project-ref>.supabase.co/auth/v1/.well-known/jwks.json
	// シークレットではない（公開鍵なので）。
	SupabaseJWKSURL string

	// AllowedUserIDs は通す Supabase の sub（auth.users.id）。
	//
	// **空だと、サインアップした人は誰でも全データを読める**（#51 / #142）。
	// JWT の検証は「Supabase が発行したか」しか見ないため。
	// シークレットではない（UUID であって鍵ではない）。
	AllowedUserIDs []string

	// VisionProjectID は推定を呼ぶ Google Cloud プロジェクト（要件 N-06）。
	//
	// **鍵ではない。** Vertex AI は Cloud Run のサービスアカウントで呼ぶので、
	// シークレットを持たない（[#304]）。
	//
	// **空なら推定を実行しない。** 未設定のまま動かしても課金は発生せず、
	// 推定のエンドポイントだけが 503 を返す。
	VisionProjectID string

	// VisionModel は推定に使うモデル。
	VisionModel string

	// VisionEndpoint は推定 API のベース URL。空なら Vertex の既定。
	//
	// **差し替えられるようにしてあるのは、課金を発生させずに経路全体を
	// 確かめるため。** 偽のサーバを立てて手元で通す。
	VisionEndpoint string

	// R2* は写真の置き場（要件 B-04、ADR-0008）。
	//
	// **未設定でも起動する。** 写真の機能だけが 503 を返す。
	R2AccountID       string
	R2Bucket          string
	R2AccessKeyID     string
	R2SecretAccessKey string

	// MealAgentJob は食事の推定ジョブ（ADR-0019）。projects/<p>/locations/<r>/jobs/<job>。
	//
	// **未設定でも起動する。** 下書きは推定待ちのまま残り、手でジョブを回せば片付く。
	MealAgentJob string

	// AuthDisabled は認証を無効にする。ローカル開発専用。
	//
	// **既定で無効にはしない。** JWKS の設定を忘れたときに黙って認証なしで
	// 起動すると、本番が開いたまま動き続ける。明示的に指定させる。
	AuthDisabled bool
}

// defaultVisionModel は推定の既定モデル。
//
// Vertex AI 上で動く（要件のコスト試算は年1,095回で年1ドル前後）。
// **short-term availability 扱いのモデルなので、いずれ終わる。**
// そのとき VISION_MODEL で差し替えられるようにしてある。
const defaultVisionModel = "gemini-3.8-flash"

// LookupEnv は os.LookupEnv と同じ形。テストで差し替えるために引数で受ける。
type LookupEnv func(key string) (string, bool)

// Load は環境変数から設定を読む。必須の値が欠けていればエラーを返す。
func Load(lookup LookupEnv) (Config, error) {
	cfg := Config{
		Port:             8080,
		DatabaseMaxConns: 5,
	}

	dsn, ok := lookup("DATABASE_URL")
	if !ok || dsn == "" {
		return Config{}, errors.New("DATABASE_URL が設定されていない")
	}
	cfg.DatabaseURL = dsn

	if v, ok := lookup("PORT"); ok && v != "" {
		port, err := strconv.Atoi(v)
		if err != nil {
			return Config{}, fmt.Errorf("PORT が数値ではない: %q", v)
		}
		cfg.Port = port
	}

	if v, ok := lookup("AUTH_DISABLED"); ok && v == "true" {
		cfg.AuthDisabled = true
	}

	// 推定は任意。設定しなければ使えないだけで、起動は通す
	if v, ok := lookup("VISION_PROJECT_ID"); ok {
		cfg.VisionProjectID = v
	}
	cfg.VisionModel = defaultVisionModel
	if v, ok := lookup("VISION_MODEL"); ok && v != "" {
		cfg.VisionModel = v
	}
	if v, ok := lookup("VISION_ENDPOINT"); ok {
		cfg.VisionEndpoint = v
	}

	// 写真も任意。設定しなければ使えないだけ
	cfg.R2AccountID, _ = lookup("R2_ACCOUNT_ID")
	cfg.R2Bucket, _ = lookup("R2_BUCKET")
	cfg.R2AccessKeyID, _ = lookup("R2_ACCESS_KEY_ID")
	cfg.R2SecretAccessKey, _ = lookup("R2_SECRET_ACCESS_KEY")
	cfg.MealAgentJob, _ = lookup("MEAL_AGENT_JOB")

	if v, ok := lookup("ALLOWED_USER_IDS"); ok {
		cfg.AllowedUserIDs = splitList(v)
	}

	if jwks, ok := lookup("SUPABASE_JWKS_URL"); ok && jwks != "" {
		cfg.SupabaseJWKSURL = jwks
	} else if !cfg.AuthDisabled {
		return Config{}, errors.New("SUPABASE_JWKS_URL が設定されていない（ローカル開発なら AUTH_DISABLED=true）")
	}

	if v, ok := lookup("DATABASE_MAX_CONNS"); ok && v != "" {
		n, err := strconv.ParseInt(v, 10, 32)
		if err != nil {
			return Config{}, fmt.Errorf("DATABASE_MAX_CONNS が数値ではない: %q", v)
		}
		cfg.DatabaseMaxConns = int32(n)
	}

	return cfg, nil
}

// LoadForMCP は MCP サーバ用の設定を読む。
//
// 認証の設定を要求しない。MCP は手元で stdio 越しに動き、DB を直接読むため
// （ADR-0010）。HTTP を待ち受けないので、認証を挟む対象が無い。
func LoadForMCP(lookup LookupEnv) (Config, error) {
	// MCP は手元の1プロセスだけ。接続は少なくてよい
	cfg := Config{DatabaseMaxConns: 2}

	dsn, ok := lookup("DATABASE_URL")
	if !ok || dsn == "" {
		return Config{}, errors.New("DATABASE_URL が設定されていない")
	}
	cfg.DatabaseURL = dsn

	return cfg, nil
}

// splitList はカンマ区切りを分ける。空要素は落とす。
func splitList(v string) []string {
	out := make([]string, 0, 2)
	for _, part := range strings.Split(v, ",") {
		if t := strings.TrimSpace(part); t != "" {
			out = append(out, t)
		}
	}

	return out
}
