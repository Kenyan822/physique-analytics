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

// MealConsult は残りの PFC からおすすめを相談するスレッド（要件 N-09 / #423）。
//
// 仕組みは食事の下書き（MealDraft）と同じ。利用者が書くと返事待ちになり、
// ジョブのエージェントが返事を書く。
type MealConsult struct {
	db DBTX
}

// NewMealConsult は MealConsult を作る。
func NewMealConsult(db DBTX) *MealConsult {
	return &MealConsult{db: db}
}

// MealConsultInput は相談の始まり。
type MealConsultInput struct {
	Date   openapi_types.Date
	Body   string
	Places []string
	// Context は送った時点の残り PFC と食品マスタ（JSON）。エージェントに渡す
	Context json.RawMessage
}

// ConsultContext は利用者がメッセージを送った時点の前提。メッセージに保存し、エージェントに渡す。
// 残りは目標が決まっていない日には無い
type ConsultContext struct {
	Remaining *openapi.Macros `json:"remaining,omitempty"`
	Target    *openapi.Macros `json:"target,omitempty"`
	Consumed  *openapi.Macros `json:"consumed,omitempty"`
	FoodItems []ConsultFood   `json:"foodItems"`
}

// ConsultFood は食品マスタのうちエージェントに渡す項目。
// **自分のプロテインなどで埋められるかを考えさせるため**に渡す
type ConsultFood struct {
	Name     string   `json:"name"`
	Qty      *string  `json:"qty,omitempty"`
	ProteinG *float32 `json:"proteinG,omitempty"`
	FatG     *float32 `json:"fatG,omitempty"`
	CarbG    *float32 `json:"carbG,omitempty"`
}

// ConsultJob はジョブが取り出した返事待ちの相談。
type ConsultJob struct {
	Consult openapi.MealConsult
	// Context は一番新しい利用者のメッセージの context（今の残りと食品マスタ）
	Context json.RawMessage
	// NewMessageIDs はまだエージェントに渡していない利用者のメッセージ
	NewMessageIDs []uuid.UUID
}

// Create は相談を作り、最初のメッセージを入れる。
func (r *MealConsult) Create(ctx context.Context, in MealConsultInput) (openapi.MealConsult, error) {
	places := in.Places
	if places == nil {
		places = []string{}
	}

	const q = `
		with c as (
			insert into meal_consults (date, place_candidates) values ($1, $2) returning id
		), m as (
			insert into meal_consult_messages (consult_id, role, body, context)
			select id, 'user', $3, $4::jsonb from c
		)
		select id from c`

	var id uuid.UUID
	if err := r.db.QueryRow(ctx, q, in.Date.Time, places, in.Body, jsonOrNil(in.Context)).Scan(&id); err != nil {
		return openapi.MealConsult{}, fmt.Errorf("相談を作れない: %w", err)
	}

	return r.Get(ctx, id)
}

// AddMessage は続けて書く。返事を書いている最中ならそのまま（終わったら返事待ちに戻る）。
func (r *MealConsult) AddMessage(ctx context.Context, id uuid.UUID, body string, msgContext json.RawMessage) (openapi.MealConsult, error) {
	const q = `
		with c as (
			update meal_consults set
				status = case when status = 'running' then 'running' else 'pending' end,
				error = null,
				updated_at = now()
			where id = $1
			returning id
		)
		insert into meal_consult_messages (consult_id, role, body, context)
		select id, 'user', $2, $3::jsonb from c
		returning consult_id`

	var got uuid.UUID
	err := r.db.QueryRow(ctx, q, id, body, jsonOrNil(msgContext)).Scan(&got)
	if errors.Is(err, pgx.ErrNoRows) {
		return openapi.MealConsult{}, fmt.Errorf("相談 %s: %w", id, ErrNotFound)
	}
	if err != nil {
		return openapi.MealConsult{}, fmt.Errorf("相談に書けない: %w", err)
	}

	return r.Get(ctx, id)
}

// Get は相談をメッセージ付きで返す。
func (r *MealConsult) Get(ctx context.Context, id uuid.UUID) (openapi.MealConsult, error) {
	list, err := r.query(ctx, `where c.id = $1`, id)
	if err != nil {
		return openapi.MealConsult{}, err
	}
	if len(list) == 0 {
		return openapi.MealConsult{}, fmt.Errorf("相談 %s: %w", id, ErrNotFound)
	}

	return list[0], nil
}

// List は新しい順に limit 件返す。
func (r *MealConsult) List(ctx context.Context, limit int) ([]openapi.MealConsult, error) {
	return r.query(ctx, `order by c.created_at desc limit $1`, limit)
}

// query は相談とメッセージを 1 文で引く。tail は where / order by。
func (r *MealConsult) query(ctx context.Context, tail string, args ...any) ([]openapi.MealConsult, error) {
	q := `
		select c.id, c.date, c.status, c.place_candidates, c.error, c.created_at, c.updated_at,
			coalesce((
				select jsonb_agg(jsonb_build_object(
					'id', m.id, 'role', m.role, 'body', m.body, 'createdAt', m.created_at,
					'remaining', m.context -> 'remaining', 'suggestions', m.suggestions
				) order by m.created_at, m.id)
				from meal_consult_messages m where m.consult_id = c.id
			), '[]'::jsonb)
		from meal_consults c ` + tail

	rows, err := r.db.Query(ctx, q, args...)
	if err != nil {
		return nil, fmt.Errorf("相談を引けない: %w", err)
	}
	defer rows.Close()

	out := []openapi.MealConsult{}
	for rows.Next() {
		var (
			c    openapi.MealConsult
			date time.Time
			msgs []byte
		)
		if err := rows.Scan(&c.Id, &date, &c.Status, &c.PlaceCandidates, &c.Error, &c.CreatedAt, &c.UpdatedAt, &msgs); err != nil {
			return nil, fmt.Errorf("相談を読めない: %w", err)
		}
		c.Date = openapi_types.Date{Time: date}
		if err := json.Unmarshal(msgs, &c.Messages); err != nil {
			return nil, fmt.Errorf("相談のメッセージを読めない: %w", err)
		}
		out = append(out, c)
	}

	return out, rows.Err()
}

// --- ジョブが使う操作 ---

// Claim は一番古い返事待ちを 1 件取り出し、返事を書いている状態にする。無ければ nil。
// staleAfter より長く書いている途中のものも取り出し直す（ジョブが落ちた残り）。
func (r *MealConsult) Claim(ctx context.Context, staleAfter time.Duration) (*ConsultJob, error) {
	const q = `
		update meal_consults set status = 'running', updated_at = now()
		where id = (
			select id from meal_consults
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
		return nil, nil //nolint:nilnil // 返事待ちが無いのは正常
	}
	if err != nil {
		return nil, fmt.Errorf("返事待ちを取り出せない: %w", err)
	}

	// **未読を先に読み、相談は後で読む。** 逆だと、間に足されたメッセージが
	// 未読に入るのに会話に入らず、返事の無いまま渡し済みになる。
	// この順なら、間に足されたものは会話に出て未読には入らず、次の返事で拾われる
	job := &ConsultJob{}
	rows, err := r.db.Query(ctx, `
		select id, context from meal_consult_messages
		where consult_id = $1 and role = 'user' and consumed_at is null
		order by created_at, id`, id)
	if err != nil {
		return nil, fmt.Errorf("未読のメッセージを引けない: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var (
			mid uuid.UUID
			raw []byte
		)
		if err := rows.Scan(&mid, &raw); err != nil {
			return nil, fmt.Errorf("メッセージを読めない: %w", err)
		}
		job.NewMessageIDs = append(job.NewMessageIDs, mid)
		if raw != nil {
			job.Context = raw
		}
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("メッセージを読めない: %w", err)
	}
	rows.Close()

	if job.Consult, err = r.Get(ctx, id); err != nil {
		return nil, err
	}
	// 新しいメッセージに context が無ければ（落ちたジョブの取り直しなど）、最後の利用者のものを使う
	if job.Context == nil {
		var raw []byte
		err := r.db.QueryRow(ctx, `
			select context from meal_consult_messages
			where consult_id = $1 and role = 'user' and context is not null
			order by created_at desc, id desc limit 1`, id).Scan(&raw)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return nil, fmt.Errorf("残りを引けない: %w", err)
		}
		job.Context = raw
	}

	return job, nil
}

// Finish は返事を書き、渡したメッセージを既読にする。
// **書いている間に足されたメッセージがあれば返事待ちに戻す**（reopenIfUnread）。
func (r *MealConsult) Finish(ctx context.Context, job *ConsultJob, reply string, suggestions json.RawMessage) error {
	const q = `
		with m as (
			update meal_consult_messages set consumed_at = now() where id = any($4::uuid[])
		), a as (
			insert into meal_consult_messages (consult_id, role, body, suggestions, consumed_at)
			values ($1, 'assistant', $2, $3::jsonb, now())
		)
		update meal_consults set status = 'answered', error = null, updated_at = now()
		where id = $1 and status = 'running'`

	if _, err := r.db.Exec(ctx, q, job.Consult.Id, reply, string(suggestions), uuidStrings(job.NewMessageIDs)); err != nil {
		return fmt.Errorf("返事を保存できない: %w", err)
	}

	return r.reopenIfUnread(ctx, job.Consult.Id)
}

// Fail は失敗を残す。**渡したメッセージは既読にする** —— 残すと次の起動で同じ失敗を繰り返す。
// 書いている間に足されたメッセージがあれば返事待ちに戻す。
// 利用者が書き直せば、もう一度返事待ちになる。
func (r *MealConsult) Fail(ctx context.Context, job *ConsultJob, message string) error {
	const q = `
		with m as (
			update meal_consult_messages set consumed_at = now() where id = any($3::uuid[])
		)
		update meal_consults set status = 'failed', error = left($2, 1000), updated_at = now()
		where id = $1 and status = 'running'`

	if _, err := r.db.Exec(ctx, q, job.Consult.Id, message, uuidStrings(job.NewMessageIDs)); err != nil {
		return fmt.Errorf("失敗を保存できない: %w", err)
	}

	return r.reopenIfUnread(ctx, job.Consult.Id)
}

// reopenIfUnread は未読のメッセージが残っていれば返事待ちに戻す。
//
// **Finish / Fail と同じ文では判定できない。** 書いている間に AddMessage が相談の行を
// ロックしていると、Finish はコミットを待ってから行を更新するが、副問い合わせは
// 文の開始時点のスナップショットで読むので、足されたメッセージが見えない。
// 別の文にすれば、その時点でコミット済みのものが見える。
// これより後に足されたものは、AddMessage 自身が返事待ちにする。
func (r *MealConsult) reopenIfUnread(ctx context.Context, id uuid.UUID) error {
	_, err := r.db.Exec(ctx, `
		update meal_consults set status = 'pending', updated_at = now()
		where id = $1 and status in ('answered', 'failed')
		  and exists (select 1 from meal_consult_messages
		              where consult_id = $1 and role = 'user' and consumed_at is null)`, id)
	if err != nil {
		return fmt.Errorf("返事待ちに戻せない: %w", err)
	}

	return nil
}

func jsonOrNil(b json.RawMessage) any {
	if len(b) == 0 {
		return nil
	}

	return string(b)
}

func uuidStrings(ids []uuid.UUID) []string {
	out := make([]string, len(ids))
	for i, id := range ids {
		out[i] = id.String()
	}

	return out
}
