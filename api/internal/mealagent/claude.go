package mealagent

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

// agentTools はエージェントが使える道具。**組み込みは読むこと・Web・手順書だけ。**
// Bash・Edit・Write は渡さない（--tools で存在自体を消す）。
var (
	// Skill は公式の成分表を探す手順（作業ディレクトリに置いたもの）を読むため
	builtinTools = []string{"Read", "WebSearch", "WebFetch", "Skill"}
	mcpTools     = []string{
		"mcp__physique__search_meals_at_place",
		"mcp__physique__get_chain_menu",
		"mcp__physique__save_chain_menu",
		// 値を JavaScript で表示しているサイトの、裏の JSON を読むため（#395）
		"mcp__physique__fetch_raw",
	}
)

// ClaudeConfig は Claude Code のヘッドレス実行の設定。
type ClaudeConfig struct {
	// Bin は claude の実行ファイル
	Bin string
	// MCPConfig はエージェント用 MCP（physique-mcp -agent）を指す設定ファイル
	MCPConfig string
	// Model は使うモデル。空なら Claude Code の既定
	Model string
	// FallbackModel は、安全装置に止められたときにやり直すモデル。空ならやり直さない。
	// 普通の食事の質問でも誤って止められることがある（2026-11-28 の検証で 28 件中 1 件）
	FallbackModel string
	Timeout       time.Duration
}

// ClaudeCLI は `claude -p` でエージェントを動かす。
//
// 認証は環境変数 CLAUDE_CODE_OAUTH_TOKEN（`claude setup-token` で発行）。
// API キーの従量課金を増やさない（ADR-0019）。
type ClaudeCLI struct {
	cfg ClaudeConfig
}

// NewClaudeCLI は ClaudeCLI を作る。
func NewClaudeCLI(cfg ClaudeConfig) *ClaudeCLI {
	if cfg.Bin == "" {
		cfg.Bin = "claude"
	}
	if cfg.Timeout == 0 {
		cfg.Timeout = 5 * time.Minute
	}

	return &ClaudeCLI{cfg: cfg}
}

// Args は下書きの推定で claude に渡す引数。テストと手元での再現のために公開している。
func (c *ClaudeCLI) Args(prompt string) []string {
	return c.argsFor(DraftTask, prompt, c.cfg.Model)
}

// TaskArgs は task で claude に渡す引数。
func (c *ClaudeCLI) TaskArgs(task Task, prompt string) []string {
	return c.argsFor(task, prompt, c.cfg.Model)
}

func (c *ClaudeCLI) argsFor(task Task, prompt, model string) []string {
	args := []string{
		"-p", prompt,
		"--output-format", "json",
		"--json-schema", task.Schema,
		"--system-prompt", task.SystemPrompt,
		"--tools", strings.Join(builtinTools, ","),
		"--allowedTools", strings.Join(append(append([]string{}, builtinTools...), mcpTools...), ","),
		// 許可していないものは確認せずに拒否する（ヘッドレスなので確認する相手がいない）
		"--permission-mode", "dontAsk",
		// 指定した MCP だけを読む。手元で動かしたときに分析用の physique が混ざらない
		"--strict-mcp-config", "--mcp-config", c.cfg.MCPConfig,
		// 作業ディレクトリの設定ファイルだけを読む。手元の ~/.claude の設定や CLAUDE.md を混ぜない
		"--setting-sources", "project",
	}
	if model != "" {
		args = append(args, "--model", model)
	}

	return args
}

// Run は1回推定する。**安全装置に止められたら、FallbackModel で1回だけやり直す。**
func (c *ClaudeCLI) Run(ctx context.Context, req Request) (Result, error) {
	res, err := c.runWith(ctx, req, c.cfg.Model)
	if err != nil && c.cfg.FallbackModel != "" && isSafeguardRefusal(err) {
		return c.runWith(ctx, req, c.cfg.FallbackModel)
	}

	return res, err
}

// isSafeguardRefusal は安全装置に止められた失敗か。Claude Code のエラー文で見分ける
func isSafeguardRefusal(err error) bool {
	return strings.Contains(err.Error(), "safeguards")
}

func (c *ClaudeCLI) runWith(ctx context.Context, req Request, model string) (Result, error) {
	ctx, cancel := context.WithTimeout(ctx, c.cfg.Timeout)
	defer cancel()

	task := req.task()
	//nolint:gosec // G204: Bin は設定（環境変数）から、引数はこのパッケージで組み立てる。シェルを通さない
	cmd := exec.CommandContext(ctx, c.cfg.Bin, c.argsFor(task, req.Prompt, model)...)
	// 写真は作業ディレクトリに置いてある。Read はここから読む
	cmd.Dir = req.WorkDir
	// 標準入力を待たせない（待つと「no stdin data received」で数秒止まる）
	cmd.Stdin = nil
	cmd.Env = os.Environ()

	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr

	if err := cmd.Run(); err != nil {
		// is_error の応答でも終了コードは 0 以外になりうる。出力があれば中身で判断する
		if stdout.Len() > 0 {
			return task.Parse(stdout.Bytes())
		}

		return Result{}, fmt.Errorf("claude が失敗した: %w: %.500s", err, stderr.String())
	}

	return task.Parse(stdout.Bytes())
}
