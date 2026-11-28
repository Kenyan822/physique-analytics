package mcpserver

import (
	"testing"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/testdb"
)

func agentFixture(t *testing.T) AgentDeps {
	t.Helper()

	tx := testdb.Begin(t)

	return AgentDeps{Drafts: repository.NewMealDraft(tx), ChainMenus: repository.NewChainMenu(tx)}
}

func TestChainMenuTools_保存した表を取得日つきで返す(t *testing.T) {
	d := agentFixture(t)
	chain := "牛丼チェーン" + testdb.RandomUUID().String()[:8]

	if _, err := saveChainMenu(t.Context(), d, saveChainMenuIn{
		Chain:      chain,
		SourceURLs: []string{"https://example.invalid/menu"},
		Items:      []chainMenuItem{{Name: "牛めし", Variant: "並", Kcal: 670, ProteinG: fptr(21.6)}},
	}); err != nil {
		t.Fatalf("save: %v", err)
	}

	got, err := getChainMenu(t.Context(), d, getChainMenuIn{Chain: chain})
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	if !got.Found || len(got.Items) != 1 || got.Items[0].Variant != "並" {
		t.Errorf("got = %+v", got)
	}
	// 取りに行き直すかの判断材料。今日保存したので 0 日
	if got.AgeDays != 0 {
		t.Errorf("AgeDays = %d, want 0", got.AgeDays)
	}
}

func TestChainMenuTools_未取得ならFoundがfalse(t *testing.T) {
	got, err := getChainMenu(t.Context(), agentFixture(t), getChainMenuIn{Chain: "存在しないチェーン"})
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	if got.Found {
		t.Errorf("got = %+v, want Found=false", got)
	}
}

func TestSaveChainMenu_品目が無ければ弾く(t *testing.T) {
	_, err := saveChainMenu(t.Context(), agentFixture(t), saveChainMenuIn{Chain: "牛丼チェーン"})
	if err == nil {
		t.Error("空の表を保存できてしまう")
	}
}

func TestNewMealAgent_記録とSQLの道具を持たない(t *testing.T) {
	ctx := t.Context()
	srv := NewMealAgent(agentFixture(t))

	// 実際にクライアントとして繋いで一覧を取る。登録の仕方に依らず、外から見える道具を確かめる
	st, ct := mcp.NewInMemoryTransports()
	if _, err := srv.Connect(ctx, st, nil); err != nil {
		t.Fatal(err)
	}
	cs, err := mcp.NewClient(&mcp.Implementation{Name: "test"}, nil).Connect(ctx, ct, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cs.Close() })

	res, err := cs.ListTools(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	names := map[string]bool{}
	for _, tool := range res.Tools {
		names[tool.Name] = true
	}
	// Web から読んだ内容に指示が埋め込まれていても、記録や任意の SQL に届かないようにする
	if names["log_meal"] || names["query"] {
		t.Errorf("道具 = %v, want log_meal と query を持たない", names)
	}
	for _, want := range []string{"search_meals_at_place", "get_chain_menu", "save_chain_menu", "fetch_raw"} {
		if !names[want] {
			t.Errorf("%s が無い", want)
		}
	}
}
