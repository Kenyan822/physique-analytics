package repository_test

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/testdb"
)

func TestClaimMealDraft_推定待ちを取り出して推定中にする(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'discarded' where status in ('pending', 'running')`); err != nil {
		t.Fatal(err)
	}
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput("大盛り"))

	job, err := repo.Claim(ctx, 15*time.Minute)
	if err != nil {
		t.Fatalf("Claim: %v", err)
	}
	if job == nil || job.Draft.Draft.Id != d.Draft.Id {
		t.Fatalf("job = %+v, want 作った下書き", job)
	}
	if len(job.NewMessages) != 1 || job.NewMessages[0].Body != "大盛り" {
		t.Errorf("NewMessages = %+v, want 一言", job.NewMessages)
	}

	again, err := repo.Claim(ctx, 15*time.Minute)
	if err != nil {
		t.Fatalf("Claim: %v", err)
	}
	if again != nil {
		t.Errorf("推定中の下書きをもう一度取り出した: %+v", again.Draft.Draft.Id)
	}
}

func TestClaimMealDraft_止まった推定中は取り出し直す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'discarded' where status in ('pending', 'running')`); err != nil {
		t.Fatal(err)
	}
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput(""))
	// ジョブが途中で落ちると running のまま残る
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'running',
		updated_at = now() - interval '1 hour' where id = $1`, d.Draft.Id); err != nil {
		t.Fatal(err)
	}

	job, err := repo.Claim(ctx, 15*time.Minute)
	if err != nil {
		t.Fatalf("Claim: %v", err)
	}
	if job == nil || job.Draft.Draft.Id != d.Draft.Id {
		t.Errorf("止まった下書きを拾っていない")
	}
}

func proposalJSON(t *testing.T, place string) json.RawMessage {
	t.Helper()

	b, err := json.Marshal(openapi.MealProposal{
		Place:   &place,
		Items:   []openapi.MealDraftItem{{Name: "牛めし 大盛", Kcal: ptr(911)}},
		Photos:  []openapi.MealProposalPhoto{{Position: 0, Role: openapi.RoleDish, Reading: "牛めし"}},
		Summary: "公式の表",
	})
	if err != nil {
		t.Fatal(err)
	}

	return b
}

func TestFinishMealDraft_提案を保存してメッセージを既読にする(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'discarded' where status in ('pending', 'running')`); err != nil {
		t.Fatal(err)
	}
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput("大盛り"))
	job, _ := repo.Claim(ctx, 15*time.Minute)

	if err := repo.Finish(ctx, job, proposalJSON(t, "牛丼屋A"), "session-1"); err != nil {
		t.Fatalf("Finish: %v", err)
	}

	got, _ := repo.Get(ctx, d.Draft.Id)
	if got.Draft.Status != openapi.MealDraftStatusProposed {
		t.Errorf("Status = %v, want proposed", got.Draft.Status)
	}
	if got.Draft.Proposal == nil || got.Draft.Proposal.Items[0].Name != "牛めし 大盛" {
		t.Errorf("Proposal = %+v", got.Draft.Proposal)
	}
	if got.AgentSessionID == nil || *got.AgentSessionID != "session-1" {
		t.Errorf("AgentSessionID = %v, want 続きから再開できるように残す", got.AgentSessionID)
	}

	var unread int
	if err := db.QueryRow(ctx, `select count(*) from meal_draft_messages
		where draft_id = $1 and consumed_at is null`, d.Draft.Id).Scan(&unread); err != nil {
		t.Fatal(err)
	}
	if unread != 0 {
		t.Errorf("未読 = %d, want 0", unread)
	}
}

func TestFinishMealDraft_推定中に届いた修正があれば推定待ちに戻す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'discarded' where status in ('pending', 'running')`); err != nil {
		t.Fatal(err)
	}
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput(""))
	job, _ := repo.Claim(ctx, 15*time.Minute)
	if _, err := repo.AddMessage(ctx, d.Draft.Id, "半分残した"); err != nil {
		t.Fatal(err)
	}

	if err := repo.Finish(ctx, job, proposalJSON(t, "牛丼屋A"), "session-1"); err != nil {
		t.Fatalf("Finish: %v", err)
	}

	got, _ := repo.Get(ctx, d.Draft.Id)
	if got.Draft.Status != openapi.MealDraftStatusPending {
		t.Errorf("Status = %v, want pending（届いた修正を次の推定で拾う）", got.Draft.Status)
	}
}

func TestFailMealDraft_失敗を残しメッセージは未読のまま(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'discarded' where status in ('pending', 'running')`); err != nil {
		t.Fatal(err)
	}
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput("大盛り"))
	job, _ := repo.Claim(ctx, 15*time.Minute)

	if err := repo.Fail(ctx, job, "タイムアウト"); err != nil {
		t.Fatalf("Fail: %v", err)
	}

	got, _ := repo.Get(ctx, d.Draft.Id)
	if got.Draft.Status != openapi.MealDraftStatusFailed || got.Draft.Error == nil {
		t.Errorf("Status = %v, Error = %v", got.Draft.Status, got.Draft.Error)
	}
	// 次に修正を足したとき、一言も一緒に渡り直す
	var unread int
	if err := db.QueryRow(ctx, `select count(*) from meal_draft_messages
		where draft_id = $1 and consumed_at is null`, d.Draft.Id).Scan(&unread); err != nil {
		t.Fatal(err)
	}
	if unread != 1 {
		t.Errorf("未読 = %d, want 1", unread)
	}
}

func TestMealsAtPlace_その店で確定した記録を回数順に返す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	repo := repository.NewMealDraft(db)

	for _, name := range []string{"牛めし 並", "牛めし 並", "カレー"} {
		d, _ := repo.Create(ctx, draftInput(""))
		if _, err := db.Exec(ctx, `update meal_drafts set status = 'proposed', place = '牛丼屋Z' where id = $1`,
			d.Draft.Id); err != nil {
			t.Fatal(err)
		}
		if _, err := repo.Confirm(ctx, d.Draft.Id, []repository.MealInput{{Name: ptr(name), Kcal: ptr(670)}}); err != nil {
			t.Fatal(err)
		}
	}

	got, err := repo.MealsAtPlace(ctx, "牛丼屋Z", 10)
	if err != nil {
		t.Fatalf("MealsAtPlace: %v", err)
	}
	if len(got) != 2 || got[0].Name != "牛めし 並" || got[0].Count != 2 {
		t.Errorf("got = %+v, want 牛めし 並 ×2 が先頭", got)
	}
}

func TestChainMenu_最新の表を返す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewChainMenu(testdb.Begin(t))

	chain := "牛丼チェーン" + testdb.RandomUUID().String()[:8]
	if _, err := repo.Save(ctx, chain, []string{"https://example.invalid/old"},
		json.RawMessage(`[{"name":"牛めし 並","kcal":650}]`)); err != nil {
		t.Fatalf("Save: %v", err)
	}
	if _, err := repo.Save(ctx, chain, []string{"https://example.invalid/new"},
		json.RawMessage(`[{"name":"牛めし 並","kcal":670}]`)); err != nil {
		t.Fatalf("Save: %v", err)
	}

	got, err := repo.Latest(ctx, chain)
	if err != nil {
		t.Fatalf("Latest: %v", err)
	}
	if got == nil || got.SourceURLs[0] != "https://example.invalid/new" {
		t.Errorf("got = %+v, want 後から保存した表", got)
	}
}

func TestChainMenu_無ければnil(t *testing.T) {
	t.Parallel()
	repo := repository.NewChainMenu(testdb.Begin(t))

	got, err := repo.Latest(t.Context(), "存在しないチェーン")
	if err != nil || got != nil {
		t.Errorf("got = %+v, err = %v", got, err)
	}
}
