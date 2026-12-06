package repository_test

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/testdb"
)

func consultContext(p float64) json.RawMessage {
	b, _ := json.Marshal(map[string]any{
		"remaining": map[string]float64{"kcal": 800, "proteinG": p, "fatG": 20, "carbG": 90},
		"foodItems": []map[string]any{{"name": "プロテイン", "qty": "1杯", "proteinG": 24}},
	})

	return b
}

func TestMealConsult_作ると返事待ちで利用者のメッセージと残りが入る(t *testing.T) {
	t.Parallel()
	repo := repository.NewMealConsult(testdb.Begin(t))

	got, err := repo.Create(t.Context(), repository.MealConsultInput{
		Date: dateOf(t, "2031-03-01"), Body: "P があと 50g 足りない", Places: []string{"コンビニA 駅前店"},
		Context: consultContext(50),
	})
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if got.Status != openapi.MealConsultStatusPending || len(got.Messages) != 1 {
		t.Fatalf("consult = %+v", got)
	}
	m := got.Messages[0]
	if m.Role != openapi.MealConsultMessageRoleUser || m.Body != "P があと 50g 足りない" {
		t.Errorf("message = %+v", m)
	}
	if m.Remaining == nil || m.Remaining.ProteinG != 50 {
		t.Errorf("remaining = %+v, want 送った時点の残り", m.Remaining)
	}
	if len(got.PlaceCandidates) != 1 {
		t.Errorf("places = %v", got.PlaceCandidates)
	}
}

func TestMealConsult_ジョブが取り出して返事を書く(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewMealConsult(testdb.Begin(t))

	c, err := repo.Create(ctx, repository.MealConsultInput{Date: dateOf(t, "2031-03-02"), Body: "夜ご飯どうしよう", Context: consultContext(40)})
	if err != nil {
		t.Fatal(err)
	}

	job, err := claimConsult(t, repo, c.Id.String())
	if err != nil {
		t.Fatal(err)
	}
	if job == nil || job.Consult.Status != openapi.MealConsultStatusRunning {
		t.Fatalf("job = %+v", job)
	}
	var jobCtx struct {
		Remaining openapi.Macros `json:"remaining"`
	}
	if err := json.Unmarshal(job.Context, &jobCtx); err != nil {
		t.Fatalf("context: %v", err)
	}
	if len(job.NewMessageIDs) != 1 || jobCtx.Remaining.ProteinG != 40 {
		t.Errorf("渡すもの = %v / %s", job.NewMessageIDs, job.Context)
	}

	suggestions := json.RawMessage(`[{"title":"コンビニA + プロテイン","items":[{"name":"サラダチキン","source":"chain","proteinG":24}],
		"total":{"kcal":250,"proteinG":48,"fatG":3,"carbG":5}}]`)
	if err := repo.Finish(ctx, job, "サラダチキンとプロテインで埋まります", suggestions); err != nil {
		t.Fatalf("Finish: %v", err)
	}

	got, err := repo.Get(ctx, c.Id)
	if err != nil {
		t.Fatal(err)
	}
	if got.Status != openapi.MealConsultStatusAnswered || len(got.Messages) != 2 {
		t.Fatalf("consult = %+v", got)
	}
	reply := got.Messages[1]
	if reply.Role != openapi.MealConsultMessageRoleAssistant || reply.Suggestions == nil || len(*reply.Suggestions) != 1 {
		t.Fatalf("返事 = %+v", reply)
	}
	if (*reply.Suggestions)[0].Items[0].Source != openapi.ConsultSourceChain {
		t.Errorf("出所 = %v", (*reply.Suggestions)[0].Items[0].Source)
	}
}

// 返事を書いている間に足したメッセージを捨てない。答え終えたら返事待ちに戻す
func TestMealConsult_書いている間に足されたら返事待ちに戻す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewMealConsult(testdb.Begin(t))

	c, err := repo.Create(ctx, repository.MealConsultInput{Date: dateOf(t, "2031-03-03"), Body: "最初", Context: consultContext(30)})
	if err != nil {
		t.Fatal(err)
	}
	job, err := claimConsult(t, repo, c.Id.String())
	if err != nil || job == nil {
		t.Fatalf("job = %v, err = %v", job, err)
	}

	if _, err := repo.AddMessage(ctx, c.Id, "やっぱり脂質少なめで", consultContext(30)); err != nil {
		t.Fatalf("AddMessage: %v", err)
	}
	if err := repo.Finish(ctx, job, "返事", json.RawMessage(`[]`)); err != nil {
		t.Fatal(err)
	}

	got, err := repo.Get(ctx, c.Id)
	if err != nil {
		t.Fatal(err)
	}
	if got.Status != openapi.MealConsultStatusPending {
		t.Errorf("status = %v, want pending（足したメッセージに答えていない）", got.Status)
	}
	// 次の取り出しでは足したものだけが新しい
	job2, err := claimConsult(t, repo, c.Id.String())
	if err != nil || job2 == nil || len(job2.NewMessageIDs) != 1 {
		t.Fatalf("job2 = %+v, err = %v", job2, err)
	}
}

func TestMealConsult_失敗を残す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewMealConsult(testdb.Begin(t))

	c, err := repo.Create(ctx, repository.MealConsultInput{Date: dateOf(t, "2031-03-04"), Body: "x", Context: consultContext(10)})
	if err != nil {
		t.Fatal(err)
	}
	job, err := claimConsult(t, repo, c.Id.String())
	if err != nil || job == nil {
		t.Fatal(err)
	}
	if err := repo.Fail(ctx, job, "タイムアウト"); err != nil {
		t.Fatal(err)
	}
	got, _ := repo.Get(ctx, c.Id)
	if got.Status != openapi.MealConsultStatusFailed || got.Error == nil || *got.Error != "タイムアウト" {
		t.Errorf("consult = %+v", got)
	}
	// 失敗のあとに書けば、もう一度返事待ちになる
	again, err := repo.AddMessage(ctx, c.Id, "もう一回", consultContext(10))
	if err != nil || again.Status != openapi.MealConsultStatusPending {
		t.Errorf("again = %+v, err = %v", again, err)
	}
}

// 返事を書いている間に足したメッセージは、ジョブが失敗しても返事待ちに残す。
// **失敗した分は渡し済みにする** —— 残すと同じ失敗を繰り返す
func TestMealConsult_失敗しても足されたメッセージは返事待ちに残す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewMealConsult(testdb.Begin(t))

	c, err := repo.Create(ctx, repository.MealConsultInput{Date: dateOf(t, "2031-03-06"), Body: "最初", Context: consultContext(10)})
	if err != nil {
		t.Fatal(err)
	}
	job, err := claimConsult(t, repo, c.Id.String())
	if err != nil || job == nil {
		t.Fatal(err)
	}
	if _, err := repo.AddMessage(ctx, c.Id, "追加", consultContext(10)); err != nil {
		t.Fatal(err)
	}
	if err := repo.Fail(ctx, job, "タイムアウト"); err != nil {
		t.Fatal(err)
	}

	got, _ := repo.Get(ctx, c.Id)
	if got.Status != openapi.MealConsultStatusPending {
		t.Fatalf("status = %v, want pending", got.Status)
	}
	next, err := claimConsult(t, repo, c.Id.String())
	if err != nil || next == nil || len(next.NewMessageIDs) != 1 || next.NewMessageIDs[0] != got.Messages[1].Id {
		t.Errorf("次に渡すもの = %+v, err = %v", next, err)
	}
}

func TestMealConsult_無い相談には足せない(t *testing.T) {
	t.Parallel()
	repo := repository.NewMealConsult(testdb.Begin(t))

	_, err := repo.AddMessage(t.Context(), testdb.RandomUUID(), "x", nil)
	if !repository.IsNotFound(err) {
		t.Errorf("err = %v, want NotFound", err)
	}
}

func TestMealConsult_一覧は新しい順(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewMealConsult(testdb.Begin(t))

	for _, b := range []string{"古い", "新しい"} {
		if _, err := repo.Create(ctx, repository.MealConsultInput{Date: dateOf(t, "2031-03-05"), Body: b, Context: consultContext(1)}); err != nil {
			t.Fatal(err)
		}
		time.Sleep(5 * time.Millisecond)
	}
	got, err := repo.List(ctx, 20)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) < 2 || got[0].Messages[0].Body != "新しい" {
		t.Errorf("一覧の先頭 = %+v", got[0])
	}
}

// claimConsult は id の相談が取り出されるまで Claim する。同じ DB に他のテストの返事待ちがあっても
// トランザクションで分かれているので見えないが、念のため id を確かめる
func claimConsult(t *testing.T, repo *repository.MealConsult, id string) (*repository.ConsultJob, error) {
	t.Helper()
	job, err := repo.Claim(t.Context(), 15*time.Minute)
	if err != nil || job == nil {
		return job, err
	}
	if job.Consult.Id.String() != id {
		t.Fatalf("別の相談を取り出した: %s", job.Consult.Id)
	}

	return job, nil
}
