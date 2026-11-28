package repository

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
)

// ChainMenu はチェーン店の栄養成分表（ADR-0019）。
//
// **上書きせず履歴で持つ。** 新商品と改定に追随するため、エージェントは取得日を見て
// 取りに行き直す。
type ChainMenu struct {
	db DBTX
}

// NewChainMenu は ChainMenu を作る。
func NewChainMenu(db DBTX) *ChainMenu {
	return &ChainMenu{db: db}
}

// ChainMenuRow は保存した成分表。Items の形はエージェントが決める（JSON の配列）。
type ChainMenuRow struct {
	Chain      string          `json:"chain"`
	SourceURLs []string        `json:"sourceUrls"`
	Items      json.RawMessage `json:"items"`
	FetchedAt  time.Time       `json:"fetchedAt"`
}

// Latest はそのチェーンの最新の表を返す。無ければ nil。
func (r *ChainMenu) Latest(ctx context.Context, chain string) (*ChainMenuRow, error) {
	const q = `
		select chain, source_urls, items, fetched_at from chain_menus
		where lower(chain) = lower($1)
		order by fetched_at desc limit 1`

	var row ChainMenuRow
	var items []byte
	err := r.db.QueryRow(ctx, q, chain).Scan(&row.Chain, &row.SourceURLs, &items, &row.FetchedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil //nolint:nilnil // 未取得は正常
	}
	if err != nil {
		return nil, fmt.Errorf("成分表を引けない: %w", err)
	}
	row.Items = items

	return &row, nil
}

// Save は取ってきた表を保存する。
func (r *ChainMenu) Save(ctx context.Context, chain string, sourceURLs []string, items json.RawMessage) (ChainMenuRow, error) {
	if sourceURLs == nil {
		sourceURLs = []string{}
	}
	// clock_timestamp にするのは、同じトランザクションで2回保存しても順序が付くように。
	// now() はトランザクションの開始時刻で固定される
	const q = `
		insert into chain_menus (chain, source_urls, items, fetched_at)
		values ($1, $2, $3::jsonb, clock_timestamp())
		returning chain, source_urls, items, fetched_at`

	var row ChainMenuRow
	var out []byte
	if err := r.db.QueryRow(ctx, q, chain, sourceURLs, string(items)).
		Scan(&row.Chain, &row.SourceURLs, &out, &row.FetchedAt); err != nil {
		return ChainMenuRow{}, fmt.Errorf("成分表を保存できない: %w", err)
	}
	row.Items = out

	return row, nil
}
