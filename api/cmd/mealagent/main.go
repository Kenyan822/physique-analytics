// Command mealagent は推定待ちの食事の下書きと、返事待ちの相談を片付けるジョブ
// （要件 N-06 / N-09、ADR-0019）。
//
// Cloud Run Jobs で動く。API が下書きや相談を作るたびに起動され、待ちが無くなるまで
// 処理して終わる。手元でも同じように動かせる:
//
//	DATABASE_URL=... R2_...=... CLAUDE_CODE_OAUTH_TOKEN=... go run ./cmd/mealagent
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/Kenyan822/physique-analytics/api/internal/blobstore"
	"github.com/Kenyan822/physique-analytics/api/internal/config"
	"github.com/Kenyan822/physique-analytics/api/internal/database"
	"github.com/Kenyan822/physique-analytics/api/internal/mealagent"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
)

func main() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))

	if err := run(); err != nil {
		slog.Error("推定のジョブが失敗した", slog.Any("error", err))
		os.Exit(1)
	}
}

func run() error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	cfg, err := config.LoadForMCP(os.LookupEnv)
	if err != nil {
		return err
	}
	r2 := blobstore.NewR2(blobstore.Config{
		AccountID:       os.Getenv("R2_ACCOUNT_ID"),
		Bucket:          os.Getenv("R2_BUCKET"),
		AccessKeyID:     os.Getenv("R2_ACCESS_KEY_ID"),
		SecretAccessKey: os.Getenv("R2_SECRET_ACCESS_KEY"),
		Endpoint:        os.Getenv("R2_ENDPOINT"),
	})
	if !r2.Enabled() {
		return errors.New("R2 が未設定。写真を取れない")
	}
	if os.Getenv("CLAUDE_CODE_OAUTH_TOKEN") == "" && os.Getenv("ANTHROPIC_API_KEY") == "" {
		// 手元で claude にログイン済みなら動くので、止めずに知らせるだけ
		slog.Warn("CLAUDE_CODE_OAUTH_TOKEN が未設定。手元のログインを使う")
	}

	pool, err := database.Open(ctx, database.Config{DSN: cfg.DatabaseURL, MaxConns: 2})
	if err != nil {
		return err
	}
	defer pool.Close()

	work, err := os.MkdirTemp("", "mealagent-")
	if err != nil {
		return fmt.Errorf("作業ディレクトリを作れない: %w", err)
	}
	defer func() { _ = os.RemoveAll(work) }()

	mcpConfig, err := writeMCPConfig(work, envOr("MEAL_AGENT_MCP_BIN", "physique-mcp"), cfg.DatabaseURL)
	if err != nil {
		return err
	}

	agent := mealagent.NewClaudeCLI(mealagent.ClaudeConfig{
		Bin:       envOr("MEAL_AGENT_CLAUDE_BIN", "claude"),
		MCPConfig: mcpConfig,
		Model:     envOr("MEAL_AGENT_MODEL", "sonnet"),
		// 安全装置に誤って止められたときのやり直し先
		FallbackModel: envOr("MEAL_AGENT_FALLBACK_MODEL", "opus"),
	})

	runner := mealagent.NewRunner(repository.NewMealDraft(pool.DB()), r2, agent, work)
	consults := mealagent.NewConsultRunner(repository.NewMealConsult(pool.DB()), agent, work)
	// 通知は任意。キーが無ければ知らせない（アプリを開けば確認待ちや相談に出る）
	if token, user := os.Getenv("PUSHOVER_TOKEN"), os.Getenv("PUSHOVER_USER"); token != "" && user != "" {
		notifier := mealagent.NewPushover(token, user, &http.Client{Timeout: 10 * time.Second})
		runner = runner.WithNotifier(notifier)
		consults = consults.WithNotifier(notifier)
	}

	// **片方が DB に書けず止まっても、もう片方は回す。** 待ちは DB に残るので次の起動で拾う
	n, derr := runner.Drain(ctx)
	m, cerr := consults.Drain(ctx)
	slog.Info("推定のジョブが終わった", slog.Int("下書き", n), slog.Int("相談", m))

	return errors.Join(derr, cerr)
}

// writeMCPConfig はエージェント用 MCP の設定を書く。
//
// 接続文字列を含むので、作業ディレクトリ（ジョブの終わりに消す）に 0600 で置く。
func writeMCPConfig(dir, bin, dsn string) (string, error) {
	cfg := map[string]any{
		"mcpServers": map[string]any{
			"physique": map[string]any{
				"command": bin,
				"args":    []string{"-agent"},
				"env":     map[string]string{"DATABASE_URL": dsn},
			},
		},
	}
	b, err := json.Marshal(cfg)
	if err != nil {
		return "", fmt.Errorf("MCP の設定を組み立てられない: %w", err)
	}
	path := filepath.Join(dir, "mcp.json")
	if err := os.WriteFile(path, b, 0o600); err != nil {
		return "", fmt.Errorf("MCP の設定を書けない: %w", err)
	}

	return path, nil
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}

	return fallback
}
