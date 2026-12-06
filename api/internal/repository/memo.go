package repository

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/timeutil"
)

// Memo は自由メモ（要件 G-01 / #414）へのアクセス。1 行だけ。
type Memo struct {
	db DBTX
}

// NewMemo は Memo を作る。
func NewMemo(db DBTX) *Memo {
	return &Memo{db: db}
}

// Get はメモを返す。まだ書いていなければ空文字で、UpdatedAt は nil。
func (r *Memo) Get(ctx context.Context) (openapi.Memo, error) {
	var (
		body string
		at   time.Time
	)
	err := r.db.QueryRow(ctx, `select body, updated_at from memo`).Scan(&body, &at)
	if errors.Is(err, pgx.ErrNoRows) {
		return openapi.Memo{Body: ""}, nil
	}
	if err != nil {
		return openapi.Memo{}, fmt.Errorf("メモを読めない: %w", err)
	}

	return openapi.Memo{Body: body, UpdatedAt: &at}, nil
}

// Put はメモを丸ごと置き換える。
func (r *Memo) Put(ctx context.Context, body string) (openapi.Memo, error) {
	const q = `
		insert into memo (body, updated_at) values ($1, $2)
		on conflict (id) do update set body = excluded.body, updated_at = excluded.updated_at
		returning body, updated_at`

	var (
		saved string
		at    time.Time
	)
	if err := r.db.QueryRow(ctx, q, body, timeutil.Now()).Scan(&saved, &at); err != nil {
		return openapi.Memo{}, fmt.Errorf("メモを保存できない: %w", err)
	}

	return openapi.Memo{Body: saved, UpdatedAt: &at}, nil
}
