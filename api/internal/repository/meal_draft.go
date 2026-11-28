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

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
)

// MealDraft は食事の下書きへのアクセス（要件 N-06 / ADR-0019）。
//
// 写真と一言からエージェントが提案を作り、利用者が確定したら meals に記録する。
// **提案はそのまま記録しない。**
type MealDraft struct {
	db DBTX
}

// NewMealDraft は MealDraft を作る。
func NewMealDraft(db DBTX) *MealDraft {
	return &MealDraft{db: db}
}

// MealDraftInput は下書きの作成の入力。
type MealDraftInput struct {
	Date openapi_types.Date
	// At は "HH:MM"（JST）
	At     *string
	Places []string
	// Note は撮影時の一言。空なら作らない
	Note   string
	Photos []MealDraftPhotoInput
}

// MealDraftPhotoInput は R2 に置いた写真。
type MealDraftPhotoInput struct {
	Key      string
	MimeType string
	TakenAt  *time.Time
}

// MealDraftRecord は下書きと、写真を取り出すためのキー。
//
// キーは API に出さない（署名付きURLにして返す）ので openapi.MealDraft の外に持つ。
// PhotoKeys[i] は Draft.Photos[i] のもの。
type MealDraftRecord struct {
	Draft     openapi.MealDraft
	PhotoKeys []string
	// AgentSessionID は前回の推定のセッション。修正文が来たら続きから再開する
	AgentSessionID *string
}

// mealDraftSelect は写真とメッセージを JSON で畳んで1行で返す。
// 1件ごとに3回引かずに済み、一覧も同じ形で取れる。
const mealDraftSelect = `
	select d.id, d.date, d.at, d.status, d.place_candidates, d.proposal, d.error,
	       d.created_at, d.updated_at, d.agent_session_id,
	       coalesce((select json_agg(json_build_object(
	                   'position', p.position, 'mimeType', p.mime_type, 'key', p.object_key)
	                   order by p.position)
	                 from meal_draft_photos p where p.draft_id = d.id), '[]'),
	       coalesce((select json_agg(json_build_object('body', m.body, 'createdAt', m.created_at)
	                   order by m.created_at)
	                 from meal_draft_messages m where m.draft_id = d.id), '[]')
	from meal_drafts d`

// Create は写真と一言つきの下書きを作る。
func (r *MealDraft) Create(ctx context.Context, in MealDraftInput) (MealDraftRecord, error) {
	keys := make([]string, len(in.Photos))
	mimes := make([]string, len(in.Photos))
	taken := make([]*time.Time, len(in.Photos))
	for i, p := range in.Photos {
		keys[i], mimes[i], taken[i] = p.Key, p.MimeType, p.TakenAt
	}
	places := in.Places
	if places == nil {
		places = []string{}
	}

	// 1文で作る。写真やメッセージの無い下書きが途中で残らない
	const q = `
		with d as (
			insert into meal_drafts (date, at, place_candidates) values ($1, $2, $3)
			returning id
		), p as (
			insert into meal_draft_photos (draft_id, position, object_key, mime_type, taken_at)
			select d.id, x.ord - 1, x.key, x.mime, x.taken
			from d, unnest($4::text[], $5::text[], $6::timestamptz[])
			        with ordinality as x(key, mime, taken, ord)
		), m as (
			insert into meal_draft_messages (draft_id, body)
			select d.id, $7 from d where $7 <> ''
		)
		select id from d`

	var id uuid.UUID
	if err := r.db.QueryRow(ctx, q, in.Date.Time, in.At, places,
		keys, mimes, taken, in.Note).Scan(&id); err != nil {
		return MealDraftRecord{}, fmt.Errorf("下書きを作れない: %w", err)
	}

	return r.Get(ctx, id)
}

// Get は下書きを1件返す。
func (r *MealDraft) Get(ctx context.Context, id uuid.UUID) (MealDraftRecord, error) {
	rec, err := scanMealDraft(r.db.QueryRow(ctx, mealDraftSelect+` where d.id = $1`, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return MealDraftRecord{}, ErrNotFound
	}

	return rec, err
}

// ListOpen は記録も破棄もしていない下書きを新しい順に返す。
func (r *MealDraft) ListOpen(ctx context.Context) ([]MealDraftRecord, error) {
	rows, err := r.db.Query(ctx, mealDraftSelect+`
		where d.status in ('pending', 'running', 'proposed', 'failed')
		order by d.created_at desc`)
	if err != nil {
		return nil, fmt.Errorf("下書きの一覧を引けない: %w", err)
	}
	defer rows.Close()

	out := make([]MealDraftRecord, 0, 8)
	for rows.Next() {
		rec, err := scanMealDraft(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, rec)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("下書きの一覧を読めない: %w", err)
	}

	return out, nil
}

// AddMessage は一言・修正を足し、推定し直す状態にする。
//
// **推定中なら状態を変えない。** 走っているジョブが終わるときに未読のメッセージを
// 見て拾い直す。ここで pending にすると、同じ下書きを2つのジョブが取り合う。
func (r *MealDraft) AddMessage(ctx context.Context, id uuid.UUID, body string) (MealDraftRecord, error) {
	const q = `
		with d as (
			update meal_drafts
			set status = case when status = 'running' then 'running' else 'pending' end,
			    updated_at = now()
			where id = $1 and status not in ('confirmed', 'discarded')
			returning id
		)
		insert into meal_draft_messages (draft_id, body)
		select id, $2 from d
		returning draft_id`

	var got uuid.UUID
	err := r.db.QueryRow(ctx, q, id, body).Scan(&got)
	if errors.Is(err, pgx.ErrNoRows) {
		return MealDraftRecord{}, r.closedOrMissing(ctx, id)
	}
	if err != nil {
		return MealDraftRecord{}, fmt.Errorf("メッセージを足せない: %w", err)
	}

	return r.Get(ctx, id)
}

// Discard は下書きを破棄する。行は消さない（どこで外れたかを後から見るため）。
func (r *MealDraft) Discard(ctx context.Context, id uuid.UUID) error {
	tag, err := r.db.Exec(ctx, `
		update meal_drafts set status = 'discarded', updated_at = now()
		where id = $1 and status <> 'confirmed'`, id)
	if err != nil {
		return fmt.Errorf("下書きを破棄できない: %w", err)
	}
	if tag.RowsAffected() == 0 {
		return r.closedOrMissing(ctx, id)
	}

	return nil
}

// Confirm は items を下書きの日時で meals に記録し、下書きを閉じる。
//
// items の Date / At は使わない（下書きのものを使う）。Source は ai_estimated に固定する。
// **確定できるのは提案が出ているか、推定に失敗したときだけ。** 推定し直している
// 最中に古い提案で記録させない。
func (r *MealDraft) Confirm(ctx context.Context, id uuid.UUID, items []MealInput) ([]openapi.Meal, error) {
	type row struct {
		Slot     *string  `json:"slot"`
		Name     *string  `json:"name"`
		Qty      *string  `json:"qty"`
		Kcal     *int     `json:"kcal"`
		ProteinG *float32 `json:"protein_g"`
		FatG     *float32 `json:"fat_g"`
		CarbG    *float32 `json:"carb_g"`
	}
	rows := make([]row, len(items))
	for i, it := range items {
		rows[i] = row{slotOrNil(it.Slot), it.Name, it.Qty, it.Kcal, it.ProteinG, it.FatG, it.CarbG}
	}
	payload, err := json.Marshal(rows)
	if err != nil {
		return nil, fmt.Errorf("記録する項目を組み立てられない: %w", err)
	}

	// 1文で、下書きを閉じるのと記録を同時に行う
	const q = `
		with d as (
			update meal_drafts set status = 'confirmed', updated_at = now()
			where id = $1 and status in ('proposed', 'failed')
			returning id, date, at
		)
		insert into meals (date, eaten_at, slot, name, qty, kcal, protein_g, fat_g, carb_g,
		                   source, draft_id)
		select d.date, d.at::time, x.slot, x.name, x.qty, x.kcal, x.protein_g, x.fat_g, x.carb_g,
		       'ai_estimated', d.id
		from d cross join jsonb_to_recordset($2::jsonb)
		     as x(slot text, name text, qty text, kcal integer,
		          protein_g numeric, fat_g numeric, carb_g numeric)
		returning ` + mealColumns

	res, err := r.db.Query(ctx, q, id, string(payload))
	if err != nil {
		return nil, fmt.Errorf("下書きを確定できない: %w", err)
	}
	defer res.Close()

	out := make([]openapi.Meal, 0, len(items))
	for res.Next() {
		m, err := scanMeal(res)
		if err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	if err := res.Err(); err != nil {
		return nil, fmt.Errorf("確定した記録を読めない: %w", err)
	}
	if len(out) == 0 {
		return nil, r.closedOrMissing(ctx, id)
	}

	return out, nil
}

// closedOrMissing は更新が0行だった理由を返す。下書きが無いのか、状態が合わないのか。
func (r *MealDraft) closedOrMissing(ctx context.Context, id uuid.UUID) error {
	var exists bool
	if err := r.db.QueryRow(ctx,
		`select exists(select 1 from meal_drafts where id = $1)`, id).Scan(&exists); err != nil {
		return fmt.Errorf("下書きの有無を確かめられない: %w", err)
	}
	if !exists {
		return ErrNotFound
	}

	return ErrConflict
}

func scanMealDraft(row pgx.Row) (MealDraftRecord, error) {
	var (
		d                  openapi.MealDraft
		status             string
		proposal           []byte
		sessionID          *string
		photosRaw, msgsRaw []byte
	)
	err := row.Scan(&d.Id, &d.Date.Time, &d.At, &status, &d.PlaceCandidates, &proposal, &d.Error,
		&d.CreatedAt, &d.UpdatedAt, &sessionID, &photosRaw, &msgsRaw)
	if err != nil {
		return MealDraftRecord{}, err
	}
	d.Status = openapi.MealDraftStatus(status)

	if proposal != nil {
		var p openapi.MealProposal
		if err := json.Unmarshal(proposal, &p); err != nil {
			return MealDraftRecord{}, fmt.Errorf("提案を読めない: %w", err)
		}
		d.Proposal = &p
	}

	var photos []struct {
		Position int    `json:"position"`
		MimeType string `json:"mimeType"`
		Key      string `json:"key"`
	}
	if err := json.Unmarshal(photosRaw, &photos); err != nil {
		return MealDraftRecord{}, fmt.Errorf("写真を読めない: %w", err)
	}
	keys := make([]string, len(photos))
	d.Photos = make([]openapi.MealDraftPhoto, len(photos))
	for i, p := range photos {
		d.Photos[i].Position, d.Photos[i].MimeType = p.Position, p.MimeType
		keys[i] = p.Key
	}

	if err := json.Unmarshal(msgsRaw, &d.Messages); err != nil {
		return MealDraftRecord{}, fmt.Errorf("メッセージを読めない: %w", err)
	}

	return MealDraftRecord{Draft: d, PhotoKeys: keys, AgentSessionID: sessionID}, nil
}
