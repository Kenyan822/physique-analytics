package repository_test

import (
	"testing"
	"time"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/testdb"
)

func TestCarryover_保存して読み戻し消す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewCarryover(testdb.Begin(t))
	day := time.Date(2026, 12, 8, 0, 0, 0, 0, time.UTC)

	got, err := repo.On(ctx, day)
	if err != nil || got != nil {
		t.Fatalf("引く前 = %+v, %v。want nil", got, err)
	}

	if err := repo.Put(ctx, day, openapi.Macros{Kcal: 100, ProteinG: 1}); err != nil {
		t.Fatalf("Put: %v", err)
	}
	// 押し直しは上書き
	want := openapi.Macros{Kcal: 360, ProteinG: 10, FatG: 20.5, CarbG: 0}
	if err := repo.Put(ctx, day, want); err != nil {
		t.Fatalf("Put: %v", err)
	}

	got, err = repo.On(ctx, day)
	if err != nil || got == nil || *got != want {
		t.Fatalf("On = %+v, %v。want %+v", got, err, want)
	}
	// 他の日には効かない
	if other, err := repo.On(ctx, day.AddDate(0, 0, 1)); err != nil || other != nil {
		t.Errorf("翌日 = %+v, %v。want nil", other, err)
	}

	if err := repo.Delete(ctx, day); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	// 無いものを消してもエラーにしない
	if err := repo.Delete(ctx, day); err != nil {
		t.Fatalf("2 回目の Delete: %v", err)
	}
	if got, err := repo.On(ctx, day); err != nil || got != nil {
		t.Errorf("消したあと = %+v, %v。want nil", got, err)
	}
}

func TestCarryover_マイナスはDBが弾く(t *testing.T) {
	t.Parallel()
	repo := repository.NewCarryover(testdb.Begin(t))

	err := repo.Put(t.Context(), time.Date(2026, 12, 8, 0, 0, 0, 0, time.UTC), openapi.Macros{Kcal: -1})
	if err == nil {
		t.Error("マイナスが保存できてしまう")
	}
}
