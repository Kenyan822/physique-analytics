package repository

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
)

// Carryover は目標から引いた前日の超過分（要件 N-10 / #427）へのアクセス。
type Carryover struct {
	db DBTX
}

// NewCarryover は Carryover を作る。
func NewCarryover(db DBTX) *Carryover {
	return &Carryover{db: db}
}

// On は date に引いた量を返す。引いていなければ nil。
func (r *Carryover) On(ctx context.Context, date time.Time) (*openapi.Macros, error) {
	const q = `select kcal, protein_g, fat_g, carb_g from target_carryovers where date = $1::date`

	var m openapi.Macros
	// **date の暦日をそのまま渡す**（manual_targets と同じ。タイムゾーンで前日に丸めない）
	err := r.db.QueryRow(ctx, q, date.Format(time.DateOnly)).Scan(&m.Kcal, &m.ProteinG, &m.FatG, &m.CarbG)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("前日の超過分を読めない: %w", err)
	}

	return &m, nil
}

// Put は date に引く量を保存する。既にあれば上書き。
func (r *Carryover) Put(ctx context.Context, date time.Time, m openapi.Macros) error {
	const q = `
		insert into target_carryovers (date, kcal, protein_g, fat_g, carb_g)
		values ($1::date, $2, $3, $4, $5)
		on conflict (date) do update set
		  kcal = excluded.kcal, protein_g = excluded.protein_g,
		  fat_g = excluded.fat_g, carb_g = excluded.carb_g, created_at = now()`

	if _, err := r.db.Exec(ctx, q, date.Format(time.DateOnly), m.Kcal, m.ProteinG, m.FatG, m.CarbG); err != nil {
		return fmt.Errorf("前日の超過分を保存できない: %w", err)
	}

	return nil
}

// Delete は date に引いた量を消す。無くてもエラーにしない。
func (r *Carryover) Delete(ctx context.Context, date time.Time) error {
	if _, err := r.db.Exec(ctx, `delete from target_carryovers where date = $1::date`, date.Format(time.DateOnly)); err != nil {
		return fmt.Errorf("前日の超過分を消せない: %w", err)
	}

	return nil
}
