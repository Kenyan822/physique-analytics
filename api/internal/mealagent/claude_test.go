package mealagent_test

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Kenyan822/physique-analytics/api/internal/mealagent"
)

// fakeClaude は --model に応じて、安全装置の拒否か成功を返す偽の claude を置く。
// **テストで本物のモデルを呼ばない**ため。呼ばれた --model を calls.txt に残す
func fakeClaude(t *testing.T) (bin, calls string) {
	t.Helper()

	dir := t.TempDir()
	calls = filepath.Join(dir, "calls.txt")
	bin = filepath.Join(dir, "claude")
	script := `#!/bin/sh
model=""
while [ $# -gt 0 ]; do [ "$1" = "--model" ] && model="$2"; shift; done
echo "$model" >> "` + calls + `"
if [ "$model" = "opus" ]; then
  echo '{"is_error":false,"session_id":"s","structured_output":{"items":[],"photos":[],"summary":"ok","confidence":"low"}}'
else
  echo '{"is_error":true,"result":"API Error: Sonnet 5.5'"'"'s safeguards flagged this message"}'
  exit 1
fi
`
	if err := os.WriteFile(bin, []byte(script), 0o700); err != nil { //nolint:gosec // G306: テスト用の実行ファイル
		t.Fatal(err)
	}

	return bin, calls
}

func TestClaudeCLI_安全装置に止められたら別のモデルでやり直す(t *testing.T) {
	t.Parallel()

	bin, calls := fakeClaude(t)
	c := mealagent.NewClaudeCLI(mealagent.ClaudeConfig{Bin: bin, MCPConfig: "/dev/null", Model: "sonnet", FallbackModel: "opus"})

	if _, err := c.Run(t.Context(), mealagent.Request{Prompt: "p", WorkDir: t.TempDir()}); err != nil {
		t.Fatalf("Run: %v", err)
	}
	b, _ := os.ReadFile(calls) //nolint:gosec // G304: t.TempDir() の下
	if got := strings.Fields(string(b)); len(got) != 2 || got[0] != "sonnet" || got[1] != "opus" {
		t.Errorf("呼んだモデル = %v, want [sonnet opus]", got)
	}
}

func TestClaudeCLI_やり直す先が無ければ失敗のまま(t *testing.T) {
	t.Parallel()

	bin, _ := fakeClaude(t)
	c := mealagent.NewClaudeCLI(mealagent.ClaudeConfig{Bin: bin, MCPConfig: "/dev/null", Model: "sonnet"})

	if _, err := c.Run(t.Context(), mealagent.Request{Prompt: "p", WorkDir: t.TempDir()}); err == nil {
		t.Error("止められたのに成功になった")
	}
}
