package repository_test

import (
	"strings"
	"testing"

	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/testdb"
)

func TestMemo_まだ書いていなければ空(t *testing.T) {
	t.Parallel()
	repo := repository.NewMemo(testdb.Begin(t))

	got, err := repo.Get(t.Context())
	if err != nil {
		t.Fatalf("Get: %v", err)
	}
	if got.Body != "" || got.UpdatedAt != nil {
		t.Errorf("Memo = %+v, want 空で updatedAt なし", got)
	}
}

func TestMemo_書いて読み戻す(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	repo := repository.NewMemo(testdb.Begin(t))

	if _, err := repo.Put(ctx, "ベンチは肩甲骨を寄せる"); err != nil {
		t.Fatalf("Put: %v", err)
	}
	// 2 回目は上書き。行は 1 つのまま
	saved, err := repo.Put(ctx, "懸垂 補助20→15")
	if err != nil {
		t.Fatalf("Put: %v", err)
	}
	if saved.Body != "懸垂 補助20→15" || saved.UpdatedAt == nil {
		t.Errorf("保存結果 = %+v", saved)
	}

	got, err := repo.Get(ctx)
	if err != nil {
		t.Fatalf("Get: %v", err)
	}
	if got.Body != "懸垂 補助20→15" {
		t.Errorf("Body = %q", got.Body)
	}
}

func TestMemo_長すぎる本文はDBが弾く(t *testing.T) {
	t.Parallel()
	repo := repository.NewMemo(testdb.Begin(t))

	if _, err := repo.Put(t.Context(), strings.Repeat("あ", 20001)); err == nil {
		t.Error("20001 文字が保存できてしまう")
	}
}
