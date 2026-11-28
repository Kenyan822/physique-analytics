//go:build e2e

// 実際の Claude Code と MCP とローカルの DB をつないで、写真から提案が返るかを見る。
// **サブスクリプションの利用枠を使う**ので、通常のテストと CI では動かさない。
//
//	docker compose up -d
//	cd api && E2E_PHOTO=/path/to/meal.jpg go test -tags e2e ./internal/mealagent -run E2E -v -timeout 15m
//
// R2 の代わりに、写真はローカルのファイルから渡す。
package mealagent_test

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/mealagent"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/timeutil"
)

//nolint:gosec // G101: compose.yaml の開発用の固定 DSN
const e2eDSN = "postgres://physique:dev@localhost:5432/physique?sslmode=disable"

// filePhotos はキーをローカルのパスとして読む。
type filePhotos struct{}

func (filePhotos) Get(_ context.Context, key string) ([]byte, error) {
	return os.ReadFile(key) //nolint:gosec // G304: E2E_PHOTO で利用者が指定したファイル
}

func TestE2E_写真から提案を作り修正で作り直す(t *testing.T) {
	photo := os.Getenv("E2E_PHOTO")
	if photo == "" {
		t.Skip("E2E_PHOTO が無い")
	}
	ctx := t.Context()

	// MCP は別プロセスで DB に繋ぐ。テストのトランザクションは見えないので、コミットして後で消す
	pool, err := pgxpool.New(ctx, e2eDSN)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)
	drafts := repository.NewMealDraft(pool)

	work := t.TempDir()
	mcpBin := filepath.Join(work, "physique-mcp")
	build := exec.CommandContext(ctx, "go", "build", "-o", mcpBin, "../../cmd/mcp")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("MCP をビルドできない: %v\n%s", err, out)
	}
	cfg, _ := json.Marshal(map[string]any{"mcpServers": map[string]any{"physique": map[string]any{
		"command": mcpBin, "args": []string{"-agent"}, "env": map[string]string{"DATABASE_URL": e2eDSN},
	}}})
	cfgPath := filepath.Join(work, "mcp.json")
	if err := os.WriteFile(cfgPath, cfg, 0o600); err != nil {
		t.Fatal(err)
	}

	// 他の推定待ちを巻き込まないように、ローカルの推定待ちは先に片付けておく
	if _, err := pool.Exec(ctx, `update meal_drafts set status = 'discarded' where status in ('pending', 'running')`); err != nil {
		t.Fatal(err)
	}

	at := "12:30"
	rec, err := drafts.Create(ctx, repository.MealDraftInput{
		Date:   openapi_types.Date{Time: timeutil.Today()},
		At:     &at,
		Places: e2ePlaces(),
		Photos: []repository.MealDraftPhotoInput{{Key: photo, MimeType: "image/jpeg"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, _ = pool.Exec(context.Background(), `delete from meal_drafts where id = $1`, rec.Draft.Id)
	})

	agent := mealagent.NewClaudeCLI(mealagent.ClaudeConfig{MCPConfig: cfgPath, Model: os.Getenv("E2E_MODEL")})
	runner := mealagent.NewRunner(drafts, filePhotos{}, agent, work)

	first := drain(t, runner, drafts, rec.Draft.Id)

	if _, err := drafts.AddMessage(ctx, rec.Draft.Id, "大盛りにした"); err != nil {
		t.Fatal(err)
	}
	second := drain(t, runner, drafts, rec.Draft.Id)

	if total(second) <= total(first) {
		t.Errorf("大盛りにしたのに kcal が増えていない: %d → %d", total(first), total(second))
	}
}

func drain(t *testing.T, r *mealagent.Runner, drafts *repository.MealDraft, id openapi_types.UUID) openapi.MealProposal {
	t.Helper()

	start := time.Now()
	if _, err := r.Drain(t.Context()); err != nil {
		t.Fatalf("Drain: %v", err)
	}
	got, err := drafts.Get(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	if got.Draft.Status != openapi.MealDraftStatusProposed || got.Draft.Proposal == nil {
		t.Fatalf("Status = %v, Error = %v", got.Draft.Status, deref(got.Draft.Error))
	}
	b, _ := json.MarshalIndent(got.Draft.Proposal, "", "  ")
	t.Logf("%.0f 秒\n%s", time.Since(start).Seconds(), b)

	return *got.Draft.Proposal
}

// e2ePlaces は店の候補。E2E_PLACES（カンマ区切り）で差し替えられる
func e2ePlaces() []string {
	if v := os.Getenv("E2E_PLACES"); v != "" {
		return strings.Split(v, ",")
	}

	return []string{"コンビニ X", "松屋 新宿店", "カフェ Y"}
}

func total(p openapi.MealProposal) int {
	n := 0
	for _, it := range p.Items {
		if it.Kcal != nil {
			n += *it.Kcal
		}
	}

	return n
}

func deref(s *string) string {
	if s == nil {
		return ""
	}

	return *s
}

// 写真なし・一言だけ（#402）。E2E_NOTE で文章を差し替えられる
func TestE2E_一言だけから提案を作る(t *testing.T) {
	note := os.Getenv("E2E_NOTE")
	if note == "" {
		t.Skip("E2E_NOTE が無い")
	}
	ctx := t.Context()

	pool, err := pgxpool.New(ctx, e2eDSN)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)
	drafts := repository.NewMealDraft(pool)

	work := t.TempDir()
	mcpBin := filepath.Join(work, "physique-mcp")
	if out, err := exec.CommandContext(ctx, "go", "build", "-o", mcpBin, "../../cmd/mcp").CombinedOutput(); err != nil {
		t.Fatalf("MCP をビルドできない: %v\n%s", err, out)
	}
	cfg, _ := json.Marshal(map[string]any{"mcpServers": map[string]any{"physique": map[string]any{
		"command": mcpBin, "args": []string{"-agent"}, "env": map[string]string{"DATABASE_URL": e2eDSN},
	}}})
	cfgPath := filepath.Join(work, "mcp.json")
	if err := os.WriteFile(cfgPath, cfg, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := pool.Exec(ctx, `update meal_drafts set status = 'discarded' where status in ('pending', 'running')`); err != nil {
		t.Fatal(err)
	}

	at := "12:30"
	rec, err := drafts.Create(ctx, repository.MealDraftInput{
		Date: openapi_types.Date{Time: timeutil.Today()}, At: &at, Note: note,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, _ = pool.Exec(context.Background(), `delete from meal_drafts where id = $1`, rec.Draft.Id)
	})

	agent := mealagent.NewClaudeCLI(mealagent.ClaudeConfig{MCPConfig: cfgPath, Model: os.Getenv("E2E_MODEL")})
	drain(t, mealagent.NewRunner(drafts, filePhotos{}, agent, work), drafts, rec.Draft.Id)
}
