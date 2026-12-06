package handler_test

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/handler"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
)

type stubMealConsults struct {
	consult  openapi.MealConsult
	created  *repository.MealConsultInput
	addedTo  uuid.UUID
	added    string
	addedCtx json.RawMessage
	notFound bool
}

func (s *stubMealConsults) Create(_ context.Context, in repository.MealConsultInput) (openapi.MealConsult, error) {
	s.created = &in
	s.consult.Date = in.Date
	s.consult.Status = openapi.MealConsultStatusPending

	return s.consult, nil
}

func (s *stubMealConsults) Get(context.Context, uuid.UUID) (openapi.MealConsult, error) {
	if s.notFound {
		return openapi.MealConsult{}, repository.ErrNotFound
	}

	return s.consult, nil
}

func (s *stubMealConsults) List(context.Context, int) ([]openapi.MealConsult, error) {
	return []openapi.MealConsult{s.consult}, nil
}

func (s *stubMealConsults) AddMessage(_ context.Context, id uuid.UUID, body string, msgCtx json.RawMessage) (openapi.MealConsult, error) {
	if s.notFound {
		return openapi.MealConsult{}, repository.ErrNotFound
	}
	s.addedTo, s.added, s.addedCtx = id, body, msgCtx

	return s.consult, nil
}

// consultServer は手動目標（P180）と食品マスタ（プロテイン）がある状態で作る。
// 残りは目標 − 食べたもの（stubMeals が空なので目標そのもの）
func consultServer(c *stubMealConsults, l *stubLauncher) http.Handler {
	mt := &stubManualTargets{current: &openapi.ManualTargets{ProteinG: 180, FatG: 70, CarbG: 250}}
	p := float32(24)
	foods := &stubFoodItems{items: []openapi.FoodItem{{Name: "プロテイン", ProteinG: &p, Components: []openapi.FoodItemComponent{}}}}

	srv := handler.New(stubPinger{}, &stubExercises{}, &stubWorkouts{},
		&stubTemplates{}, &stubSync{}, &stubTransfer{}, &stubBody{}, &stubMeals{}, &stubPlan{}, &stubSeries{},
		&stubMealSets{}, &stubContests{}, &stubBlood{}, &stubPhotos{}, &stubBlobs{}).
		WithManualTargets(mt).WithFoodItems(foods)
	if c == nil {
		return handler.NewRouter(srv)
	}

	return handler.NewRouter(srv.WithMealDrafts(&stubMealDrafts{}, &stubUploader{}, l).WithMealConsults(c))
}

// consultContext は保存された context を読む。中身はエージェントに渡す前提
type consultContext struct {
	Remaining *openapi.Macros `json:"remaining"`
	Target    *openapi.Macros `json:"target"`
	FoodItems []struct {
		Name     string   `json:"name"`
		ProteinG *float32 `json:"proteinG"`
	} `json:"foodItems"`
}

func TestCreateMealConsult_残りと食品マスタを添えて保存しジョブを起こす(t *testing.T) {
	t.Parallel()
	c, l := &stubMealConsults{}, &stubLauncher{}

	rec := postJSON(t, consultServer(c, l), http.MethodPost, "/v1/meal-consults", map[string]any{
		"date": "2026-11-01", "body": "  夜ご飯どうしよう  ", "places": []string{"コンビニA"},
	})
	if rec.Code != http.StatusAccepted {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	if c.created == nil || c.created.Body != "夜ご飯どうしよう" || len(c.created.Places) != 1 {
		t.Fatalf("created = %+v", c.created)
	}

	var got consultContext
	if err := json.Unmarshal(c.created.Context, &got); err != nil {
		t.Fatalf("context = %s (%v)", c.created.Context, err)
	}
	if got.Remaining == nil || got.Remaining.ProteinG != 180 || got.Target == nil {
		t.Errorf("remaining = %+v target = %+v", got.Remaining, got.Target)
	}
	if len(got.FoodItems) != 1 || got.FoodItems[0].Name != "プロテイン" {
		t.Errorf("foodItems = %+v", got.FoodItems)
	}
	if l.calls != 1 {
		t.Errorf("launch = %d, want 1", l.calls)
	}
}

func TestCreateMealConsult_入力を確かめる(t *testing.T) {
	t.Parallel()

	tooManyPlaces := make([]string, 11)
	for i := range tooManyPlaces {
		tooManyPlaces[i] = "店"
	}
	tests := []struct {
		name string
		body map[string]any
	}{
		{"本文が空白だけ", map[string]any{"date": "2026-11-01", "body": "   "}},
		{"本文が長すぎる", map[string]any{"date": "2026-11-01", "body": strings.Repeat("あ", 1001)}},
		{"店が多すぎる", map[string]any{"date": "2026-11-01", "body": "夜", "places": tooManyPlaces}},
		{"店名が空", map[string]any{"date": "2026-11-01", "body": "夜", "places": []string{""}}},
		{"店名が長すぎる", map[string]any{"date": "2026-11-01", "body": "夜", "places": []string{strings.Repeat("店", 101)}}},
		{"日付が無い", map[string]any{"body": "夜"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			c := &stubMealConsults{}
			rec := postJSON(t, consultServer(c, &stubLauncher{}), http.MethodPost, "/v1/meal-consults", tt.body)
			if rec.Code != http.StatusUnprocessableEntity || c.created != nil {
				t.Errorf("status = %d, created = %v", rec.Code, c.created != nil)
			}
		})
	}
}

// 置き場所が無い設定では一覧は空、作るのは 422
func TestMealConsult_設定が無ければ使えない(t *testing.T) {
	t.Parallel()
	srv := consultServer(nil, nil)

	rec := postJSON(t, srv, http.MethodGet, "/v1/meal-consults", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"items":[]`) {
		t.Errorf("list: status = %d, body = %s", rec.Code, rec.Body)
	}
	rec = postJSON(t, srv, http.MethodPost, "/v1/meal-consults", map[string]any{"date": "2026-11-01", "body": "夜"})
	if rec.Code != http.StatusUnprocessableEntity {
		t.Errorf("create: status = %d", rec.Code)
	}
}

func TestAddMealConsultMessage_その相談の日の残りを添える(t *testing.T) {
	t.Parallel()
	id := uuid.New()
	c := &stubMealConsults{consult: openapi.MealConsult{Id: id, Date: openapi_types.Date{Time: time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)}}}
	l := &stubLauncher{}

	rec := postJSON(t, consultServer(c, l), http.MethodPost, "/v1/meal-consults/"+id.String()+"/messages",
		map[string]any{"body": "コンビニBなら？"})
	if rec.Code != http.StatusAccepted {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	if c.addedTo != id || c.added != "コンビニBなら？" {
		t.Errorf("added = %s %q", c.addedTo, c.added)
	}
	var got consultContext
	if err := json.Unmarshal(c.addedCtx, &got); err != nil || got.Remaining == nil {
		t.Errorf("context = %s (%v)", c.addedCtx, err)
	}
	if l.calls != 1 {
		t.Errorf("launch = %d, want 1", l.calls)
	}
}

func TestAddMealConsultMessage_無い相談は404(t *testing.T) {
	t.Parallel()

	rec := postJSON(t, consultServer(&stubMealConsults{notFound: true}, &stubLauncher{}), http.MethodPost,
		"/v1/meal-consults/"+uuid.NewString()+"/messages", map[string]any{"body": "?"})
	if rec.Code != http.StatusNotFound {
		t.Errorf("status = %d, body = %s", rec.Code, rec.Body)
	}
}

func TestGetMealConsult_返す(t *testing.T) {
	t.Parallel()
	id := uuid.New()
	c := &stubMealConsults{consult: openapi.MealConsult{Id: id, Status: openapi.MealConsultStatusAnswered,
		Messages: []openapi.MealConsultMessage{}, PlaceCandidates: []string{}}}

	rec := postJSON(t, consultServer(c, nil), http.MethodGet, "/v1/meal-consults/"+id.String(), nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"answered"`) {
		t.Errorf("status = %d, body = %s", rec.Code, rec.Body)
	}

	rec = postJSON(t, consultServer(&stubMealConsults{notFound: true}, nil), http.MethodGet, "/v1/meal-consults/"+id.String(), nil)
	if rec.Code != http.StatusNotFound {
		t.Errorf("not found: status = %d", rec.Code)
	}
}
