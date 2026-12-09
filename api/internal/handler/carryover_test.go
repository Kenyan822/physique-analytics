package handler_test

import (
	"context"
	"encoding/json"
	"net/http"
	"testing"
	"time"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/handler"
)

// stubCarryovers は前日の超過分の置き場所の差し替え。
type stubCarryovers struct {
	byDate map[string]openapi.Macros
}

func (s *stubCarryovers) On(_ context.Context, date time.Time) (*openapi.Macros, error) {
	if m, ok := s.byDate[date.Format(time.DateOnly)]; ok {
		return &m, nil
	}

	return nil, nil
}

func (s *stubCarryovers) Put(_ context.Context, date time.Time, m openapi.Macros) error {
	if s.byDate == nil {
		s.byDate = map[string]openapi.Macros{}
	}
	s.byDate[date.Format(time.DateOnly)] = m

	return nil
}

func (s *stubCarryovers) Delete(_ context.Context, date time.Time) error {
	delete(s.byDate, date.Format(time.DateOnly))

	return nil
}

// 目標は P150 F60 C250 = 2140kcal。値は公開してよい架空のもの（ADR-0002）
var carryTarget = &openapi.ManualTargets{ProteinG: 150, FatG: 60, CarbG: 250}

// 前日は 2500kcal・P160 F80 C240 を食べた → 超過は 360kcal・P10・F20（C は足りていないので 0）
func overYesterday() *stubMeals {
	return &stubMeals{byDate: map[string][]openapi.Meal{
		"2026-12-07": {{Name: ptr("a"), Kcal: ptr32i(2500), ProteinG: ptr32(160), FatG: ptr32(80), CarbG: ptr32(240)}},
		"2026-12-08": {{Name: ptr("b"), Kcal: ptr32i(500), ProteinG: ptr32(40), FatG: ptr32(10), CarbG: ptr32(60)}},
	}}
}

func carryServer(mt *stubManualTargets, c *stubCarryovers, m *stubMeals) http.Handler {
	srv := handler.New(stubPinger{}, &stubExercises{}, &stubWorkouts{},
		&stubTemplates{}, &stubSync{}, &stubTransfer{}, &stubBody{}, m, &stubPlan{}, &stubSeries{},
		&stubMealSets{}, &stubContests{}, &stubBlood{}, &stubPhotos{}, &stubBlobs{})

	return handler.NewRouter(srv.WithManualTargets(mt).WithCarryovers(c))
}

func decodeTargets(t *testing.T, body []byte) openapi.DailyTargets {
	t.Helper()
	var got openapi.DailyTargets
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("decode: %v", err)
	}

	return got
}

func TestGetDailyTargets_前日の超過を引けると知らせる(t *testing.T) {
	t.Parallel()

	rec := postJSON(t, carryServer(&stubManualTargets{current: carryTarget}, &stubCarryovers{}, overYesterday()),
		http.MethodGet, "/v1/targets/2026-12-08", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}

	got := decodeTargets(t, rec.Body.Bytes())
	want := openapi.Macros{Kcal: 360, ProteinG: 10, FatG: 20, CarbG: 0}
	if got.CarryoverAvailable == nil || *got.CarryoverAvailable != want {
		t.Errorf("carryoverAvailable = %+v, want %+v", got.CarryoverAvailable, want)
	}
	// **自動では引かない**
	if got.Carryover != nil {
		t.Errorf("carryover = %+v, want null", got.Carryover)
	}
	if got.Target == nil || got.Target.Kcal != 2140 {
		t.Errorf("target = %+v, want 2140kcal のまま", got.Target)
	}
}

func TestPutTargetCarryover_記録に足す(t *testing.T) {
	t.Parallel()

	store := &stubCarryovers{}
	rec := postJSON(t, carryServer(&stubManualTargets{current: carryTarget}, store, overYesterday()),
		http.MethodPut, "/v1/targets/2026-12-08/carryover", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}

	got := decodeTargets(t, rec.Body.Bytes())
	want := openapi.Macros{Kcal: 360, ProteinG: 10, FatG: 20, CarbG: 0}
	if saved, ok := store.byDate["2026-12-08"]; !ok || saved != want {
		t.Errorf("保存 = %+v, want %+v", saved, want)
	}
	if got.Carryover == nil || *got.Carryover != want {
		t.Errorf("carryover = %+v, want %+v", got.Carryover, want)
	}
	if got.CarryoverAvailable != nil {
		t.Errorf("足したあとは carryoverAvailable = null。got %+v", got.CarryoverAvailable)
	}
	// **目標は変えない。** 超過分は記録の側に足す
	if want := (openapi.Macros{Kcal: 2140, ProteinG: 150, FatG: 60, CarbG: 250}); got.Target == nil || *got.Target != want {
		t.Errorf("target = %+v, want %+v", got.Target, want)
	}
	if want := (openapi.Macros{Kcal: 1280, ProteinG: 100, FatG: 30, CarbG: 190}); got.Remaining == nil || *got.Remaining != want {
		t.Errorf("remaining = %+v, want %+v", got.Remaining, want)
	}
	if want := (openapi.Macros{Kcal: 860, ProteinG: 50, FatG: 30, CarbG: 60}); got.Consumed != want {
		t.Errorf("consumed = %+v, want %+v", got.Consumed, want)
	}
}

func TestPutTargetCarryover_引けないときは422(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name  string
		mt    *stubManualTargets
		meals *stubMeals
	}{
		{"前日に超過が無い", &stubManualTargets{current: carryTarget}, &stubMeals{byDate: map[string][]openapi.Meal{
			"2026-12-07": {{Name: ptr("a"), Kcal: ptr32i(1800), ProteinG: ptr32(150), FatG: ptr32(50), CarbG: ptr32(200)}},
		}}},
		{"前日に目標が無い", &stubManualTargets{
			byDate: map[string]*openapi.ManualTargets{"2026-12-07": nil}, current: carryTarget,
		}, overYesterday()},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			store := &stubCarryovers{}
			rec := postJSON(t, carryServer(tt.mt, store, tt.meals),
				http.MethodPut, "/v1/targets/2026-12-08/carryover", nil)

			if rec.Code != http.StatusUnprocessableEntity {
				t.Errorf("status = %d, want 422, body = %s", rec.Code, rec.Body)
			}
			if len(store.byDate) != 0 {
				t.Errorf("保存してはいけない: %+v", store.byDate)
			}
		})
	}
}

func TestDeleteTargetCarryover_取り消すと目標が戻る(t *testing.T) {
	t.Parallel()

	store := &stubCarryovers{byDate: map[string]openapi.Macros{
		"2026-12-08": {Kcal: 360, ProteinG: 10, FatG: 20},
	}}
	rec := postJSON(t, carryServer(&stubManualTargets{current: carryTarget}, store, overYesterday()),
		http.MethodDelete, "/v1/targets/2026-12-08/carryover", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}

	got := decodeTargets(t, rec.Body.Bytes())
	if len(store.byDate) != 0 {
		t.Errorf("消えていない: %+v", store.byDate)
	}
	if got.Carryover != nil || got.Target == nil || got.Target.Kcal != 2140 {
		t.Errorf("carryover = %+v, target = %+v", got.Carryover, got.Target)
	}
	// 取り消したらまた引ける
	if got.CarryoverAvailable == nil {
		t.Error("carryoverAvailable = null")
	}
}

func TestGetDailyTargets_足した分は前日の合計に含める(t *testing.T) {
	t.Parallel()

	// 前日に 1000kcal 足していて合計 3500kcal、目標 2140kcal → 超過は 1360kcal。
	// **前日に表示していた合計**で比べる
	store := &stubCarryovers{byDate: map[string]openapi.Macros{
		"2026-12-07": {Kcal: 1000},
	}}
	rec := postJSON(t, carryServer(&stubManualTargets{current: carryTarget}, store, overYesterday()),
		http.MethodGet, "/v1/targets/2026-12-08", nil)

	got := decodeTargets(t, rec.Body.Bytes())
	if got.CarryoverAvailable == nil || got.CarryoverAvailable.Kcal != 1360 {
		t.Errorf("carryoverAvailable = %+v, want 1360kcal", got.CarryoverAvailable)
	}
}

func TestPutTargetCarryover_超過が大きいと残りは負になる(t *testing.T) {
	t.Parallel()

	// 前日に 5000kcal・C800 食べた → 超過 2860kcal・C550。
	// 目標は変えず、**残りは 0 で止めない**（あとどれだけ削るかが分からなくなる）
	meals := &stubMeals{byDate: map[string][]openapi.Meal{
		"2026-12-07": {{Name: ptr("a"), Kcal: ptr32i(5000), ProteinG: ptr32(150), FatG: ptr32(60), CarbG: ptr32(800)}},
		"2026-12-08": overYesterday().byDate["2026-12-08"],
	}}
	rec := postJSON(t, carryServer(&stubManualTargets{current: carryTarget}, &stubCarryovers{}, meals),
		http.MethodPut, "/v1/targets/2026-12-08/carryover", nil)

	got := decodeTargets(t, rec.Body.Bytes())
	if got.Target == nil || got.Target.Kcal != 2140 {
		t.Errorf("target = %+v, want 2140kcal のまま", got.Target)
	}
	if got.Remaining == nil || got.Remaining.Kcal != -1220 || got.Remaining.CarbG != -360 {
		t.Errorf("remaining = %+v, want -1220kcal・C-360", got.Remaining)
	}
}

func TestGetDailyTargets_目標が出せない日も足した量は返す(t *testing.T) {
	t.Parallel()

	// フェーズはあるが記録が足りず TDEE を推定できない → target は null。
	// 足した行は残っているので、**足していないように見せない**
	store := &stubCarryovers{byDate: map[string]openapi.Macros{"2026-10-31": {Kcal: 360}}}
	srv := handler.New(stubPinger{}, &stubExercises{}, &stubWorkouts{},
		&stubTemplates{}, &stubSync{}, &stubTransfer{}, &stubBody{}, &stubMeals{},
		&stubPlan{plan: planWithPhase()}, &stubSeries{points: series(5, "2026-10-31", 75, 2100)},
		&stubMealSets{}, &stubContests{}, &stubBlood{}, &stubPhotos{}, &stubBlobs{})
	rec := postJSON(t, handler.NewRouter(srv.WithCarryovers(store)), http.MethodGet, "/v1/targets/2026-10-31", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}

	got := decodeTargets(t, rec.Body.Bytes())
	if got.Target != nil {
		t.Fatalf("前提: target = %+v, want null", got.Target)
	}
	if got.Carryover == nil || got.Carryover.Kcal != 360 {
		t.Errorf("carryover = %+v, want 360kcal", got.Carryover)
	}
	if got.Consumed.Kcal != 360 {
		t.Errorf("consumed.kcal = %v, want 360（足した分）", got.Consumed.Kcal)
	}
}
