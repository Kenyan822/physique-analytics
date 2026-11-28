package repository

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	openapi_types "github.com/oapi-codegen/runtime/types"
)

// --- エージェントのジョブが使う操作（ADR-0019） ---
//
// API からは呼ばない。ジョブ（cmd/mealagent）と、エージェント用の MCP が使う。

// AgentJob は取り出した推定待ちの下書き。
type AgentJob struct {
	Draft MealDraftRecord
	// NewMessages はまだエージェントに渡していない一言・修正文（古い順）
	NewMessages []AgentMessage
}

// AgentMessage はエージェントに渡すメッセージ。
type AgentMessage struct {
	ID   uuid.UUID
	Body string
}

// Claim は一番古い推定待ちを1件取り出し、推定中にする。無ければ nil を返す。
//
// **staleAfter より長く推定中のものも取り出し直す。** ジョブが途中で落ちると
// running のまま残り、誰も拾わなくなる。
// 複数のジョブが同時に動いても、skip locked で同じ下書きを取り合わない。
func (r *MealDraft) Claim(ctx context.Context, staleAfter time.Duration) (*AgentJob, error) {
	const q = `
		update meal_drafts set status = 'running', updated_at = now()
		where id = (
			select id from meal_drafts
			where status = 'pending'
			   or (status = 'running' and updated_at < now() - make_interval(secs => $1))
			order by created_at
			for update skip locked
			limit 1
		)
		returning id`

	var id uuid.UUID
	err := r.db.QueryRow(ctx, q, staleAfter.Seconds()).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil //nolint:nilnil // 推定待ちが無いのは正常
	}
	if err != nil {
		return nil, fmt.Errorf("推定待ちを取り出せない: %w", err)
	}

	rec, err := r.Get(ctx, id)
	if err != nil {
		return nil, err
	}

	rows, err := r.db.Query(ctx, `
		select id, body from meal_draft_messages
		where draft_id = $1 and consumed_at is null
		order by created_at`, id)
	if err != nil {
		return nil, fmt.Errorf("未読のメッセージを引けない: %w", err)
	}
	defer rows.Close()

	job := &AgentJob{Draft: rec}
	for rows.Next() {
		var m AgentMessage
		if err := rows.Scan(&m.ID, &m.Body); err != nil {
			return nil, fmt.Errorf("メッセージを読めない: %w", err)
		}
		job.NewMessages = append(job.NewMessages, m)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("メッセージを読めない: %w", err)
	}

	return job, nil
}

// Finish は提案を保存し、渡したメッセージを既読にする。
//
// **推定中に届いた修正があれば推定待ちに戻す。** 確認待ちにすると、
// 利用者が足した修正が反映されないまま止まる。
// 推定中に破棄されていたら何もしない。
func (r *MealDraft) Finish(ctx context.Context, job *AgentJob, proposal json.RawMessage, sessionID string) error {
	consumed := job.messageIDs()

	// 既読にする CTE の結果は同じ文の他の部分から見えないので、
	// 「まだ未読のもの」は今回渡した id を除いて数える
	const q = `
		with m as (
			update meal_draft_messages set consumed_at = now() where id = any($4::uuid[])
		)
		update meal_drafts set
			proposal = $2::jsonb,
			place = left($2::jsonb ->> 'place', 100),
			agent_session_id = $3,
			error = null,
			updated_at = now(),
			status = case
				when exists (select 1 from meal_draft_messages
				             where draft_id = $1 and consumed_at is null and not (id = any($4::uuid[])))
				then 'pending' else 'proposed' end
		where id = $1 and status = 'running'`

	if _, err := r.db.Exec(ctx, q, job.Draft.Draft.Id, string(proposal), sessionID, consumed); err != nil {
		return fmt.Errorf("提案を保存できない: %w", err)
	}

	return nil
}

// Fail は推定の失敗を残す。**メッセージは未読のまま。** 次に推定するときに渡り直す。
//
// 推定中に届いた修正があれば推定待ちに戻す（その修正で直る失敗かもしれない）。
func (r *MealDraft) Fail(ctx context.Context, job *AgentJob, message string) error {
	const q = `
		update meal_drafts set
			error = left($2, 1000),
			updated_at = now(),
			status = case
				when exists (select 1 from meal_draft_messages
				             where draft_id = $1 and consumed_at is null and not (id = any($3::uuid[])))
				then 'pending' else 'failed' end
		where id = $1 and status = 'running'`

	if _, err := r.db.Exec(ctx, q, job.Draft.Draft.Id, message, job.messageIDs()); err != nil {
		return fmt.Errorf("失敗を残せない: %w", err)
	}

	return nil
}

// messageIDs は文字列で返す。[]uuid.UUID のままだと pgx が配列の要素型を決められず、
// 文の中で型が推論できない位置（CTE だけで使う引数など）で encode に失敗する
func (j *AgentJob) messageIDs() []string {
	ids := make([]string, len(j.NewMessages))
	for i, m := range j.NewMessages {
		ids[i] = m.ID.String()
	}

	return ids
}

// PlaceMeal はその店で記録した食事（品名ごと）。値は直近の記録のもの。
type PlaceMeal struct {
	Name     string
	Qty      *string
	Kcal     *int
	ProteinG *float32
	FatG     *float32
	CarbG    *float32
	Count    int
	LastDate openapi_types.Date
}

// MealsAtPlace はその店で確定した記録を、回数の多い順に返す。
//
// 店名は部分一致で引く。エージェントは「チェーン名」と「チェーン名 + 店舗名」の
// どちらでも引きうる。
func (r *MealDraft) MealsAtPlace(ctx context.Context, place string, limit int) ([]PlaceMeal, error) {
	const q = `
		select m.name,
		       (array_agg(m.qty       order by m.date desc, m.created_at desc))[1],
		       (array_agg(m.kcal      order by m.date desc, m.created_at desc))[1],
		       (array_agg(m.protein_g order by m.date desc, m.created_at desc))[1],
		       (array_agg(m.fat_g     order by m.date desc, m.created_at desc))[1],
		       (array_agg(m.carb_g    order by m.date desc, m.created_at desc))[1],
		       count(*), max(m.date)
		from meals m
		join meal_drafts d on d.id = m.draft_id
		where m.deleted_at is null and m.name is not null
		  and d.place ilike '%' || $1 || '%'
		group by m.name
		order by count(*) desc, max(m.date) desc
		limit $2`

	rows, err := r.db.Query(ctx, q, place, limit)
	if err != nil {
		return nil, fmt.Errorf("店の記録を引けない: %w", err)
	}
	defer rows.Close()

	out := make([]PlaceMeal, 0, limit)
	for rows.Next() {
		var p PlaceMeal
		if err := rows.Scan(&p.Name, &p.Qty, &p.Kcal, &p.ProteinG, &p.FatG, &p.CarbG,
			&p.Count, &p.LastDate.Time); err != nil {
			return nil, fmt.Errorf("店の記録を読めない: %w", err)
		}
		out = append(out, p)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("店の記録を読めない: %w", err)
	}

	return out, nil
}
