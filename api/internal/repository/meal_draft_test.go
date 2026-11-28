package repository_test

import (
	"testing"
	"time"

	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/testdb"
)

func draftInput(note string) repository.MealDraftInput {
	at := "12:30"

	return repository.MealDraftInput{
		Date:   openapi_types.Date{Time: time.Date(2028, 6, 15, 0, 0, 0, 0, time.UTC)},
		At:     &at,
		Places: []string{"牛丼屋A", "カフェB"},
		Note:   note,
		Photos: []repository.MealDraftPhotoInput{
			{Key: "meals/a.jpg", MimeType: "image/jpeg"},
			{Key: "meals/b.jpg", MimeType: "image/jpeg"},
		},
	}
}

func TestCreateMealDraft_写真と一言つきで作れる(t *testing.T) {
	t.Parallel()
	repo := repository.NewMealDraft(testdb.Begin(t))

	got, err := repo.Create(t.Context(), draftInput("大盛り"))
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if got.Draft.Status != openapi.MealDraftStatusPending {
		t.Errorf("Status = %v, want pending", got.Draft.Status)
	}
	if len(got.Draft.Photos) != 2 || got.Draft.Photos[1].Position != 1 {
		t.Errorf("Photos = %+v, want 送った順に 2 枚", got.Draft.Photos)
	}
	// 写真の取り出しに使うキーは、写真の並びと揃っている
	if len(got.PhotoKeys) != 2 || got.PhotoKeys[1] != "meals/b.jpg" {
		t.Errorf("PhotoKeys = %v", got.PhotoKeys)
	}
	if len(got.Draft.Messages) != 1 || got.Draft.Messages[0].Body != "大盛り" {
		t.Errorf("Messages = %+v, want 一言が 1 件", got.Draft.Messages)
	}
	if len(got.Draft.PlaceCandidates) != 2 {
		t.Errorf("PlaceCandidates = %v", got.Draft.PlaceCandidates)
	}
}

func TestCreateMealDraft_一言が無ければメッセージは作らない(t *testing.T) {
	t.Parallel()
	repo := repository.NewMealDraft(testdb.Begin(t))

	got, err := repo.Create(t.Context(), draftInput(""))
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if len(got.Draft.Messages) != 0 {
		t.Errorf("Messages = %+v, want 0 件", got.Draft.Messages)
	}
}

func TestListOpenMealDrafts_記録済みと破棄は出さない(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	repo := repository.NewMealDraft(db)

	open, _ := repo.Create(ctx, draftInput(""))
	discarded, _ := repo.Create(ctx, draftInput(""))
	if err := repo.Discard(ctx, discarded.Draft.Id); err != nil {
		t.Fatalf("Discard: %v", err)
	}

	got, err := repo.ListOpen(ctx)
	if err != nil {
		t.Fatalf("ListOpen: %v", err)
	}
	ids := map[openapi_types.UUID]bool{}
	for _, d := range got {
		ids[d.Draft.Id] = true
	}
	if !ids[open.Draft.Id] {
		t.Error("推定待ちの下書きが一覧に無い")
	}
	if ids[discarded.Draft.Id] {
		t.Error("破棄した下書きが一覧に出ている")
	}
}

func TestAddMealDraftMessage_推定待ちに戻す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput(""))
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'proposed' where id = $1`, d.Draft.Id); err != nil {
		t.Fatal(err)
	}

	got, err := repo.AddMessage(ctx, d.Draft.Id, "並じゃなくて大盛り")
	if err != nil {
		t.Fatalf("AddMessage: %v", err)
	}
	if got.Draft.Status != openapi.MealDraftStatusPending {
		t.Errorf("Status = %v, want pending", got.Draft.Status)
	}
	if len(got.Draft.Messages) != 1 {
		t.Errorf("Messages = %d 件, want 1", len(got.Draft.Messages))
	}
}

func TestAddMealDraftMessage_推定中なら状態を変えない(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput(""))
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'running' where id = $1`, d.Draft.Id); err != nil {
		t.Fatal(err)
	}

	// 走っているジョブが終わったあと、未読のメッセージを見て拾い直す
	got, err := repo.AddMessage(ctx, d.Draft.Id, "半分残した")
	if err != nil {
		t.Fatalf("AddMessage: %v", err)
	}
	if got.Draft.Status != openapi.MealDraftStatusRunning {
		t.Errorf("Status = %v, want running", got.Draft.Status)
	}
}

func TestAddMealDraftMessage_記録済みには足せない(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput(""))
	if err := repo.Discard(ctx, d.Draft.Id); err != nil {
		t.Fatal(err)
	}

	_, err := repo.AddMessage(ctx, d.Draft.Id, "大盛り")
	if !repository.IsConflict(err) {
		t.Errorf("err = %v, want conflict", err)
	}
}

func TestGetMealDraft_無ければNotFound(t *testing.T) {
	t.Parallel()
	repo := repository.NewMealDraft(testdb.Begin(t))

	_, err := repo.Get(t.Context(), testdb.RandomUUID())
	if !repository.IsNotFound(err) {
		t.Errorf("err = %v, want not found", err)
	}
}

func TestConfirmMealDraft_食事を記録して下書きを閉じる(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	db := testdb.Begin(t)
	repo := repository.NewMealDraft(db)

	d, _ := repo.Create(ctx, draftInput(""))
	if _, err := db.Exec(ctx, `update meal_drafts set status = 'proposed' where id = $1`, d.Draft.Id); err != nil {
		t.Fatal(err)
	}

	slot := openapi.Lunch
	got, err := repo.Confirm(ctx, d.Draft.Id, []repository.MealInput{
		{Slot: &slot, Name: ptr("牛めし 大盛"), Kcal: ptr(911), ProteinG: ptr(float32(24.4))},
		{Slot: &slot, Name: ptr("生卵"), Kcal: ptr(76)},
	})
	if err != nil {
		t.Fatalf("Confirm: %v", err)
	}
	if len(got) != 2 {
		t.Fatalf("記録 = %d 件, want 2", len(got))
	}
	// 日付と時刻は下書きのもの。推定は ai_estimated として残す
	if got[0].Date.Format("2006-01-02") != "2028-06-15" || got[0].At == nil || *got[0].At != "12:30" {
		t.Errorf("日時 = %v %v, want 下書きの日時", got[0].Date, got[0].At)
	}
	if got[0].Source != openapi.MealSourceAiEstimated {
		t.Errorf("Source = %v, want ai_estimated", got[0].Source)
	}

	var linked int
	if err := db.QueryRow(ctx, `select count(*) from meals where draft_id = $1`, d.Draft.Id).Scan(&linked); err != nil {
		t.Fatal(err)
	}
	if linked != 2 {
		t.Errorf("draft_id で辿れる記録 = %d, want 2", linked)
	}

	after, _ := repo.Get(ctx, d.Draft.Id)
	if after.Draft.Status != openapi.MealDraftStatusConfirmed {
		t.Errorf("Status = %v, want confirmed", after.Draft.Status)
	}
}

func TestConfirmMealDraft_推定中は確定できない(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewMealDraft(testdb.Begin(t))

	d, _ := repo.Create(ctx, draftInput(""))

	// 修正を受けて推定し直している最中に、古い提案で記録させない
	_, err := repo.Confirm(ctx, d.Draft.Id, []repository.MealInput{{Name: ptr("牛めし"), Kcal: ptr(670)}})
	if !repository.IsConflict(err) {
		t.Errorf("err = %v, want conflict", err)
	}
}
