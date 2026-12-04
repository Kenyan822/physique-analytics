package repository

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"
	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/analytics"
)

// Analysis は分析用の読み取り。MCP から使う（ADR-0010）。
type Analysis struct {
	db DBTX
}

// NewAnalysis は Analysis を作る。
func NewAnalysis(db DBTX) *Analysis {
	return &Analysis{db: db}
}

// DailySeries は期間内の日次記録を日付の昇順で返す。
//
// **集計はしない。** 平均や回帰は analytics 側の責務にしてある（ADR-0011）。
// SQL で avg や regr_slope を書くと、分析の正が SQL と Go に割れる。
// ここで足しているのは1日の中の食事だけで、日をまたぐ集計はしていない。
//
// 未記録の項目は nil のまま返す。0 で埋めると「HRV 0」として
// 回復不足を誤検知する。
//
// **摂取は meals が正。** daily_metrics にも kcal / PFC の列があるが誰も
// 書かないので、そこから引くと摂取の記録日数が常に0になり、TDEE が
// 永久に出なかった（#325）。daily_metrics へ写す同期は持たない（#316）。
//
// 行の土台は daily_metrics と meals の**日付の和**。daily_metrics から
// select すると、食事だけ記録した日が系列ごと落ちる。
//
// **ざっくり入力（source: rough）がある日は、その日ごと摂取から外す。**
// rough は飲み会・外食の当て推量なので TDEE の母数に入れない。rough の行
// だけ抜くと、同じ日の手入力との合計が1日分に足りず、平均が低く出る。
func (r *Analysis) DailySeries(ctx context.Context, from, to openapi_types.Date) ([]analytics.DailyPoint, error) {
	const q = `
		with intake as (
			select date,
			       sum(kcal)::float8      as kcal,
			       sum(protein_g)::float8 as protein_g,
			       sum(fat_g)::float8     as fat_g,
			       sum(carb_g)::float8    as carb_g
			from meals
			where deleted_at is null and date >= $1 and date <= $2
			group by date
			having count(*) filter (where source = 'rough') = 0
		),
		days as (
			select date from daily_metrics
			where deleted_at is null and date >= $1 and date <= $2
			union
			select date from intake
		)
		select d.date, m.weight_kg, m.bodyfat_pct,
		       i.kcal, i.protein_g, i.fat_g, i.carb_g,
		       m.sleep_h, m.steps, m.fatigue, m.hrv_ms, m.resting_hr, m.deep_sleep_min
		from days d
		left join daily_metrics m on m.date = d.date and m.deleted_at is null
		left join intake i on i.date = d.date
		order by d.date`

	rows, err := r.db.Query(ctx, q, from.Time, to.Time)
	if err != nil {
		return nil, fmt.Errorf("日次記録の系列を引けない: %w", err)
	}
	defer rows.Close()

	out := make([]analytics.DailyPoint, 0, 32)
	for rows.Next() {
		var p analytics.DailyPoint
		if err := rows.Scan(&p.Date, &p.WeightKg, &p.BodyfatPct, &p.Kcal,
			&p.ProteinG, &p.FatG, &p.CarbG, &p.SleepH,
			&p.Steps, &p.Fatigue, &p.HrvMs, &p.RestingHr, &p.DeepSleepMin); err != nil {
			return nil, fmt.Errorf("日次記録の系列を読めない: %w", err)
		}
		out = append(out, p)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("日次記録の系列を読めない: %w", err)
	}

	return out, nil
}

// liftedKg は**実際に挙げた重さ**の SQL 式（#335）。
//
// 自重の種目（懸垂・ディップス）は weight_kg に入れる数字が無い。
// 0 のまま集計すると、何セットやってもトン数も e1RM も 0 になる。
//
//	自重      →  その日の体重 + weight_kg（加重は正・補助は負。#405）
//	それ以外  →  weight_kg
//
// 補助が体重以上だと 0 以下になる。**トン数では greatest(…, 0) で 0 に倒す**
// （analytics.UsableLoad と同じ判断。引き算にすると実態より低く出る）。
//
// **体重はその日以前の直近を使う。** 毎日測っているとは限らない。
// 1つも無ければ null になり、`bodyweightKnown` で行ごと外す。
//
// `%[1]s` にはセットの別名、`%[2]s` には日付を持つ側の別名を入れる。
const liftedKgFmt = `case when %[1]s.bodyweight
	then (select d.weight_kg from daily_metrics d
	      where d.deleted_at is null and d.weight_kg is not null
	        and d.date <= %[2]s.date
	      order by d.date desc limit 1) + %[1]s.weight_kg
	else %[1]s.weight_kg end`

// bodyweightKnown は**体重が分かる行だけ**に絞る条件（#335）。
//
// 自重なのに体重が1つも無い行を 0 として混ぜると、トン数が実態より低く出る。
// **数えないより、間違った数を出す方が害が大きい。**
const bodyweightKnownFmt = `(not %[1]s.bodyweight or exists (
	select 1 from daily_metrics d
	where d.deleted_at is null and d.weight_kg is not null and d.date <= %[2]s.date))`

// DailyTonnage は1日のトン数。
type DailyTonnage struct {
	Date      openapi_types.Date
	TonnageKg float64
}

// DailyTonnage は期間内の日別トン数を返す（要件 A-12）。
//
// トレーニングをしていない日は行ごと無い。0 を埋めると「休んだ日」と
// 「記録し忘れた日」が同じになり、相関が歪む。
func (r *Analysis) DailyTonnage(ctx context.Context, from, to openapi_types.Date) ([]DailyTonnage, error) {
	q := fmt.Sprintf(`
		select s.date, sum(greatest(%[1]s, 0) * ws.reps) as tonnage
		from workout_sets ws
		join workout_sessions s on s.id = ws.session_id
		where ws.deleted_at is null and s.deleted_at is null
		  and s.date >= $1 and s.date <= $2
		  and %[2]s
		group by s.date
		order by s.date`,
		fmt.Sprintf(liftedKgFmt, "ws", "s"),
		fmt.Sprintf(bodyweightKnownFmt, "ws", "s"))

	rows, err := r.db.Query(ctx, q, from.Time, to.Time)
	if err != nil {
		return nil, fmt.Errorf("日別トン数を引けない: %w", err)
	}
	defer rows.Close()

	out := make([]DailyTonnage, 0, 64)
	for rows.Next() {
		var t DailyTonnage
		if err := rows.Scan(&t.Date.Time, &t.TonnageKg); err != nil {
			return nil, fmt.Errorf("日別トン数を読めない: %w", err)
		}
		out = append(out, t)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("日別トン数を読めない: %w", err)
	}

	return out, nil
}

// MuscleVolume は部位ごとの週間ボリューム。
type MuscleVolume struct {
	MuscleGroup openapi.MuscleGroup
	Sets        int
	TonnageKg   float64
}

// WeeklyVolume は期間内の部位別セット数とトン数を返す。
//
// 「有効セット数」は単純なセット数。ウォームアップを除く仕組みは持っていない
// （RIR で区別できるが、記録の運用が固まってから入れる）。
func (r *Analysis) WeeklyVolume(ctx context.Context, from, to openapi_types.Date) ([]MuscleVolume, error) {
	q := fmt.Sprintf(`
		select e.muscle_group,
		       count(*)::int as sets,
		       coalesce(sum(greatest(%[1]s, 0) * s.reps), 0)::float8 as tonnage
		from workout_sets s
		join workout_sessions ws on ws.id = s.session_id and ws.deleted_at is null
		join exercises e on e.id = s.exercise_id
		where s.deleted_at is null
		  and ws.date between $1::date and $2::date
		group by e.muscle_group
		order by sets desc`,
		fmt.Sprintf(liftedKgFmt, "s", "ws"))

	rows, err := r.db.Query(ctx, q, from.Time, to.Time)
	if err != nil {
		return nil, fmt.Errorf("部位別ボリュームを引けない: %w", err)
	}
	defer rows.Close()

	out := make([]MuscleVolume, 0, 13)
	for rows.Next() {
		var (
			v  MuscleVolume
			mg string
		)
		if err := rows.Scan(&mg, &v.Sets, &v.TonnageKg); err != nil {
			return nil, fmt.Errorf("部位別ボリュームを読めない: %w", err)
		}
		v.MuscleGroup = openapi.MuscleGroup(mg)
		out = append(out, v)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("部位別ボリュームを読めない: %w", err)
	}

	return out, nil
}

// E1RMPoint は1日分の推定1RM。
type E1RMPoint struct {
	Date     openapi_types.Date
	BestE1RM float64
	Sets     int
}

// ExerciseHistory は種目の日別の最大 e1RM を古い順に返す。
//
// 傾きの回帰に使うので昇順。計算できないセット（RIR 未記録・限界12レップ超）は
// 除外し、その日に計算できるセットが1つも無ければ点を作らない。
func (r *Analysis) ExerciseHistory(ctx context.Context, exerciseID uuid.UUID, from, to openapi_types.Date) ([]E1RMPoint, error) {
	// e1RM の計算は Go 側でやる。SQL に式を書くと analytics と二重管理になり、
	// 「Python と一致すること」の検証対象が増える
	q := fmt.Sprintf(`
		select ws.date, (%[1]s) as weight_kg, s.reps, s.rir
		from workout_sets s
		join workout_sessions ws on ws.id = s.session_id and ws.deleted_at is null
		where s.exercise_id = $1
		  and s.deleted_at is null
		  and ws.date between $2::date and $3::date
		  and %[2]s
		order by ws.date`,
		fmt.Sprintf(liftedKgFmt, "s", "ws"),
		fmt.Sprintf(bodyweightKnownFmt, "s", "ws"))

	rows, err := r.db.Query(ctx, q, exerciseID, from.Time, to.Time)
	if err != nil {
		return nil, fmt.Errorf("種目の履歴を引けない: %w", err)
	}
	defer rows.Close()

	byDate := map[time.Time]*E1RMPoint{}
	order := []time.Time{}

	for rows.Next() {
		var (
			date   time.Time
			weight float32
			reps   int
			rir    *int
		)
		if err := rows.Scan(&date, &weight, &reps, &rir); err != nil {
			return nil, fmt.Errorf("種目の履歴を読めない: %w", err)
		}
		if !analytics.UsableForE1RM(reps, rir) || !analytics.UsableLoad(float64(weight)) {
			continue
		}

		v := analytics.E1RM(float64(weight), float64(reps), float64(*rir))
		p, ok := byDate[date]
		if !ok {
			p = &E1RMPoint{Date: openapi_types.Date{Time: date}}
			byDate[date] = p
			order = append(order, date)
		}
		p.Sets++
		if v > p.BestE1RM {
			p.BestE1RM = v
		}
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("種目の履歴を読めない: %w", err)
	}

	out := make([]E1RMPoint, 0, len(order))
	for _, d := range order {
		out = append(out, *byDate[d])
	}

	return out, nil
}

// --- 読み取り専用クエリ ---

// QueryResult は任意クエリの結果。
type QueryResult struct {
	Columns []string
	Rows    [][]any

	// Truncated は limit で打ち切ったか
	Truncated bool
}

// ErrWriteQuery は書き込みを含むクエリであることを表す。
var ErrWriteQuery = errors.New("読み取り専用のクエリだけ実行できる")

// 書き込み・DDL・権限変更のキーワード。
// 単語境界で見る（"created_at" のような列名に反応しないため）。
var writeKeywords = regexp.MustCompile(
	`(?i)\b(insert|update|delete|drop|truncate|alter|create|grant|revoke|comment|copy|vacuum|reindex|call|do|merge|refresh|set|reset|listen|notify|lock)\b`)

// Query は読み取り専用のクエリを実行する（MCP 用）。
//
// **事前に定義できない質問に答えるための口**（ADR-0010）。
// 「睡眠6時間未満だった翌日の e1RM」のような質問は固定のツールでは扱えない。
//
// 安全側に倒すため、次の3段で守る。
//  1. select / with で始まることを要求する
//  2. 書き込み系のキーワードを含むものを弾く（CTE に隠した delete も）
//  3. 複数文（セミコロン区切り）を弾く
//
// **これでも完全ではない。** 本来は接続自体を読み取り専用ロールにするのが正しく、
// MCP を外部に公開するなら必須になる（issue に切り出す）。
func (r *Analysis) Query(ctx context.Context, sql string, limit int) (QueryResult, error) {
	if err := checkReadOnly(sql); err != nil {
		return QueryResult{}, err
	}
	if limit <= 0 {
		limit = 100
	}

	rows, err := r.db.Query(ctx, sql)
	if err != nil {
		// MCP 経由で Claude が自分で直せるよう、DB のエラーをそのまま返す
		return QueryResult{}, fmt.Errorf("クエリが失敗した: %w", err)
	}
	defer rows.Close()

	out := QueryResult{Rows: [][]any{}}
	for _, fd := range rows.FieldDescriptions() {
		out.Columns = append(out.Columns, fd.Name)
	}

	for rows.Next() {
		if len(out.Rows) >= limit {
			out.Truncated = true
			break
		}
		vals, err := rows.Values()
		if err != nil {
			return QueryResult{}, fmt.Errorf("結果を読めない: %w", err)
		}
		out.Rows = append(out.Rows, vals)
	}
	if err := rows.Err(); err != nil && !out.Truncated {
		return QueryResult{}, fmt.Errorf("結果を読めない: %w", err)
	}

	return out, nil
}

func checkReadOnly(sql string) error {
	trimmed := strings.TrimSpace(sql)
	if trimmed == "" {
		return fmt.Errorf("%w: 空のクエリ", ErrWriteQuery)
	}

	// 複数文を弾く。末尾のセミコロン1つだけは許す
	body := strings.TrimSuffix(trimmed, ";")
	if strings.Contains(body, ";") {
		return fmt.Errorf("%w: 複数の文は実行できない", ErrWriteQuery)
	}

	lower := strings.ToLower(body)
	if !strings.HasPrefix(lower, "select") && !strings.HasPrefix(lower, "with") {
		return fmt.Errorf("%w: select か with で始める必要がある", ErrWriteQuery)
	}

	// with x as (delete ... returning ...) select * from x を弾く
	if m := writeKeywords.FindString(body); m != "" {
		return fmt.Errorf("%w: %q を含んでいる", ErrWriteQuery, m)
	}

	return nil
}
