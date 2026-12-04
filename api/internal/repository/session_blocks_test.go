package repository_test

import (
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/testdb"
)

// 同じ日に同じ種目を別の塊（行）として並べる（#406）。
// 最初にベンチ、最後にもう一度軽くベンチ —— 2つの行に分かれて残る

func blocksOf(exerciseIDs ...uuid.UUID) []repository.BlockInput {
	out := make([]repository.BlockInput, 0, len(exerciseIDs))
	for _, id := range exerciseIDs {
		out = append(out, repository.BlockInput{ExerciseID: id})
	}

	return out
}

func blockIDs(items []openapi.SessionExercise) []uuid.UUID {
	ids := make([]uuid.UUID, 0, len(items))
	for _, it := range items {
		ids = append(ids, it.Id)
	}

	return ids
}

func TestReplaceSessionBlocks_同じ種目を別の塊として並べられる(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	tx := testdb.Begin(t)
	repo := repository.NewWorkout(tx)
	a, b, _ := seedThreeExercises(t, tx)
	sid := newSession(t, repo)

	got, err := repo.ReplaceSessionBlocks(ctx, sid, blocksOf(a, b, a))
	if err != nil {
		t.Fatalf("ReplaceSessionBlocks: %v", err)
	}
	if !sameIDs(exerciseIDs(got), []uuid.UUID{a, b, a}) {
		t.Fatalf("並び = %v, want [a b a]", exerciseIDs(got))
	}
	if got[0].Id == got[2].Id {
		t.Error("同じ種目の2行が同じ塊になっている")
	}

	// **id を送れば塊を残して並びだけ変わる**
	ids := blockIDs(got)
	moved := []repository.BlockInput{
		{ID: &ids[2], ExerciseID: a}, {ID: &ids[0], ExerciseID: a}, {ID: &ids[1], ExerciseID: b},
	}
	got, err = repo.ReplaceSessionBlocks(ctx, sid, moved)
	if err != nil {
		t.Fatalf("並べ替え: %v", err)
	}
	if !sameIDs(blockIDs(got), []uuid.UUID{ids[2], ids[0], ids[1]}) {
		t.Errorf("塊の並び = %v, want %v", blockIDs(got), []uuid.UUID{ids[2], ids[0], ids[1]})
	}
	for i, it := range got {
		if it.ItemOrder != i+1 {
			t.Errorf("itemOrder[%d] = %d, want %d", i, it.ItemOrder, i+1)
		}
	}

	// クライアントが振った id でも作れる（オフラインで作るため）
	own := uuid.New()
	got, err = repo.ReplaceSessionBlocks(ctx, sid, append(moved, repository.BlockInput{ID: &own, ExerciseID: b}))
	if err != nil {
		t.Fatalf("クライアントの id で足す: %v", err)
	}
	if got[3].Id != own {
		t.Errorf("足した塊の id = %v, want %v", got[3].Id, own)
	}
}

func TestReplaceSessionBlocks_仕様に合わない入力は弾く(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	tx := testdb.Begin(t)
	repo := repository.NewWorkout(tx)
	a, b, _ := seedThreeExercises(t, tx)
	sid := newSession(t, repo)
	other := newSession(t, repo)

	initial, err := repo.ReplaceSessionBlocks(ctx, sid, blocksOf(a, b, a))
	if err != nil {
		t.Fatalf("初期リスト: %v", err)
	}
	ids := blockIDs(initial)
	// 2つ目の a の塊にセットを記録する
	if _, err := repo.CreateSet(ctx, sid, repository.SetInput{
		ExerciseID: a, SessionExerciseID: &ids[2], SetNo: 1, WeightKg: 40, Reps: 10, RIR: ptr(3),
	}); err != nil {
		t.Fatalf("CreateSet: %v", err)
	}
	otherBlocks, err := repo.ReplaceSessionBlocks(ctx, other, blocksOf(a))
	if err != nil {
		t.Fatalf("別のセッション: %v", err)
	}

	tests := []struct {
		name string
		in   []repository.BlockInput
	}{
		{"セットがある塊を外す", []repository.BlockInput{{ID: &ids[0], ExerciseID: a}, {ID: &ids[1], ExerciseID: b}}},
		{"同じ塊を2回", []repository.BlockInput{{ID: &ids[0], ExerciseID: a}, {ID: &ids[0], ExerciseID: a}, {ID: &ids[2], ExerciseID: a}}},
		{"塊の種目を変える", []repository.BlockInput{{ID: &ids[0], ExerciseID: b}, {ID: &ids[2], ExerciseID: a}}},
		{"別のセッションの塊", []repository.BlockInput{{ID: &otherBlocks[0].Id, ExerciseID: a}, {ID: &ids[2], ExerciseID: a}}},
		{"存在しない種目", []repository.BlockInput{{ExerciseID: uuid.New()}, {ID: &ids[2], ExerciseID: a}}},
	}
	for _, tt := range tests {
		_, err := repo.ReplaceSessionBlocks(ctx, sid, tt.in)
		if !errors.Is(err, repository.ErrInvalid) {
			t.Errorf("%s: err = %v, want ErrInvalid", tt.name, err)
		}
	}

	s, err := repo.GetSession(ctx, sid)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if !sameIDs(blockIDs(s.Exercises), ids) {
		t.Errorf("弾いたのにリストが変わった: %v, want %v", blockIDs(s.Exercises), ids)
	}
}

// **塊を送らないセットは、その日のその種目の最後の塊に入る**（古いクライアント）。
// 塊を指定すればそこに入る。塊が1つも無ければ null のまま
func TestCreateSet_塊の割り当て(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	tx := testdb.Begin(t)
	repo := repository.NewWorkout(tx)
	a, b, c := seedThreeExercises(t, tx)
	sid := newSession(t, repo)

	blocks, err := repo.ReplaceSessionBlocks(ctx, sid, blocksOf(a, b, a))
	if err != nil {
		t.Fatalf("ReplaceSessionBlocks: %v", err)
	}
	first, last := blocks[0].Id, blocks[2].Id

	tests := []struct {
		name     string
		in       repository.SetInput
		want     *uuid.UUID
		wantFKey bool
	}{
		{"指定した塊に入る", repository.SetInput{ExerciseID: a, SessionExerciseID: &first, SetNo: 1}, &first, false},
		{"指定しなければ最後の塊", repository.SetInput{ExerciseID: a, SetNo: 2}, &last, false},
		{"塊の無い種目は null", repository.SetInput{ExerciseID: c, SetNo: 1}, nil, false},
		{"種目の違う塊は入らない", repository.SetInput{ExerciseID: b, SessionExerciseID: &first, SetNo: 1}, nil, true},
	}
	for _, tt := range tests {
		tt.in.WeightKg, tt.in.Reps, tt.in.RIR = 60, 8, ptr(2)
		got, err := repo.CreateSet(ctx, sid, tt.in)
		if tt.wantFKey {
			if !repository.IsForeignKeyViolation(err) {
				t.Errorf("%s: err = %v, want 外部キー違反", tt.name, err)
			}
			// 失敗した文のあとはトランザクションが使えないので最後に置いてある
			continue
		}
		if err != nil {
			t.Fatalf("%s: CreateSet: %v", tt.name, err)
		}
		if !sameBlock(got.SessionExerciseId, tt.want) {
			t.Errorf("%s: sessionExerciseId = %v, want %v", tt.name, got.SessionExerciseId, tt.want)
		}
	}
}

// セットを直すとき、塊を送らなければ今の塊を保つ。種目を変えたら、その種目の最後の塊に移る
func TestUpdateSet_塊を保つ(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	tx := testdb.Begin(t)
	repo := repository.NewWorkout(tx)
	a, b, _ := seedThreeExercises(t, tx)
	sid := newSession(t, repo)

	blocks, err := repo.ReplaceSessionBlocks(ctx, sid, blocksOf(a, b, a))
	if err != nil {
		t.Fatalf("ReplaceSessionBlocks: %v", err)
	}
	set, err := repo.CreateSet(ctx, sid, repository.SetInput{
		ExerciseID: a, SessionExerciseID: &blocks[0].Id, SetNo: 1, WeightKg: 60, Reps: 8, RIR: ptr(2),
	})
	if err != nil {
		t.Fatalf("CreateSet: %v", err)
	}

	kept, err := repo.UpdateSet(ctx, set.Id, repository.SetInput{ExerciseID: a, SetNo: 1, WeightKg: 62.5, Reps: 8, RIR: ptr(2)})
	if err != nil {
		t.Fatalf("UpdateSet: %v", err)
	}
	if !sameBlock(kept.SessionExerciseId, &blocks[0].Id) {
		t.Errorf("塊 = %v, want %v（送らなければ保つ）", kept.SessionExerciseId, blocks[0].Id)
	}

	moved, err := repo.UpdateSet(ctx, set.Id, repository.SetInput{ExerciseID: b, SetNo: 1, WeightKg: 62.5, Reps: 8, RIR: ptr(2)})
	if err != nil {
		t.Fatalf("種目を変える: %v", err)
	}
	if !sameBlock(moved.SessionExerciseId, &blocks[1].Id) {
		t.Errorf("塊 = %v, want %v（変えた種目の塊）", moved.SessionExerciseId, blocks[1].Id)
	}
}

// **塊ができる前に記録したセット（null）は、種目の最初の塊に入る。**
// 種目リストが空の日にセットを打ち、あとから並べたときに宙に浮かせない
func TestReplaceSessionBlocks_塊の無いセットは最初の塊に入る(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	tx := testdb.Begin(t)
	repo := repository.NewWorkout(tx)
	a, b, _ := seedThreeExercises(t, tx)
	sid := newSession(t, repo)

	set, err := repo.CreateSet(ctx, sid, repository.SetInput{ExerciseID: a, SetNo: 1, WeightKg: 60, Reps: 8, RIR: ptr(2)})
	if err != nil {
		t.Fatalf("CreateSet: %v", err)
	}
	if set.SessionExerciseId != nil {
		t.Fatalf("塊が無いのに %v に入った", set.SessionExerciseId)
	}

	// 塊の無いセットがある種目を外すのは今までどおり弾く
	if _, err := repo.ReplaceSessionBlocks(ctx, sid, blocksOf(b)); !errors.Is(err, repository.ErrInvalid) {
		t.Errorf("セットのある種目を外す err = %v, want ErrInvalid", err)
	}

	blocks, err := repo.ReplaceSessionBlocks(ctx, sid, blocksOf(b, a, a))
	if err != nil {
		t.Fatalf("ReplaceSessionBlocks: %v", err)
	}
	s, err := repo.GetSession(ctx, sid)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if len(s.Sets) != 1 || !sameBlock(s.Sets[0].SessionExerciseId, &blocks[1].Id) {
		t.Errorf("セットの塊 = %+v, want %v（a の最初の塊）", s.Sets, blocks[1].Id)
	}
}

// **古いクライアント（exerciseIds）は種目ごとに最初の塊を使う。**
// 塊の id が変わらないので、そこに属するセットはそのまま残る
func TestReplaceSessionExercises_古いクライアントは最初の塊を使う(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	tx := testdb.Begin(t)
	repo := repository.NewWorkout(tx)
	a, b, _ := seedThreeExercises(t, tx)
	sid := newSession(t, repo)

	blocks, err := repo.ReplaceSessionBlocks(ctx, sid, blocksOf(a, b, a))
	if err != nil {
		t.Fatalf("ReplaceSessionBlocks: %v", err)
	}
	if _, err := repo.CreateSet(ctx, sid, repository.SetInput{
		ExerciseID: a, SessionExerciseID: &blocks[2].Id, SetNo: 1, WeightKg: 40, Reps: 10, RIR: ptr(3),
	}); err != nil {
		t.Fatalf("CreateSet: %v", err)
	}

	// 2つ目の a の塊にはセットがあるので、塊を知らないクライアントからは外せない
	if _, err := repo.ReplaceSessionExercises(ctx, sid, []uuid.UUID{b, a}); !errors.Is(err, repository.ErrInvalid) {
		t.Errorf("セットのある2つ目の塊が消える err = %v, want ErrInvalid", err)
	}

	if err := repo.DeleteSet(ctx, mustOnlySet(t, repo, sid)); err != nil {
		t.Fatalf("DeleteSet: %v", err)
	}
	got, err := repo.ReplaceSessionExercises(ctx, sid, []uuid.UUID{b, a})
	if err != nil {
		t.Fatalf("ReplaceSessionExercises: %v", err)
	}
	if !sameIDs(blockIDs(got), []uuid.UUID{blocks[1].Id, blocks[0].Id}) {
		t.Errorf("塊 = %v, want [b の塊, a の最初の塊]", blockIDs(got))
	}
}

// **分析は種目ごとに数える。** 塊が分かれても同じ種目（#406）
func TestWeeklyVolume_塊が分かれても同じ種目として数える(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	tx := testdb.Begin(t)
	repo := repository.NewWorkout(tx)
	analysis := repository.NewAnalysis(tx)
	bench := firstExercise(t, repository.NewExercise(tx), openapi.Chest)

	date := jstDate(2033, 6, 10)
	s, err := repo.CreateSession(ctx, repository.SessionInput{Date: date})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	blocks, err := repo.ReplaceSessionBlocks(ctx, s.Id, blocksOf(bench.Id, bench.Id))
	if err != nil {
		t.Fatalf("ReplaceSessionBlocks: %v", err)
	}
	for i, in := range []repository.SetInput{
		{SessionExerciseID: &blocks[0].Id, WeightKg: 80, Reps: 8, RIR: ptr(2)}, // E1RM 106.67
		{SessionExerciseID: &blocks[1].Id, WeightKg: 50, Reps: 10, RIR: ptr(2)},
	} {
		in.ExerciseID, in.SetNo = bench.Id, i+1
		if _, err := repo.CreateSet(ctx, s.Id, in); err != nil {
			t.Fatalf("CreateSet: %v", err)
		}
	}

	vol, err := analysis.WeeklyVolume(ctx, date, date)
	if err != nil {
		t.Fatalf("WeeklyVolume: %v", err)
	}
	var found bool
	for _, v := range vol {
		if v.MuscleGroup != bench.MuscleGroup {
			continue
		}
		found = true
		if v.Sets != 2 || v.TonnageKg != 80*8+50*10 {
			t.Errorf("セット数 %d・トン数 %v, want 2・1140（両方の塊）", v.Sets, v.TonnageKg)
		}
	}
	if !found {
		t.Fatal("胸の行が無い")
	}

	hist, err := analysis.ExerciseHistory(ctx, bench.Id, date, date)
	if err != nil {
		t.Fatalf("ExerciseHistory: %v", err)
	}
	if len(hist) != 1 || hist[0].Sets != 2 {
		t.Errorf("履歴 = %+v, want その日1点・2セット", hist)
	}
}

// 前回値は種目の全セットを返し、どの塊のセットかを添える（クライアントが行ごとに分けられる）
func TestLastPerformance_塊を添える(t *testing.T) {
	t.Parallel()
	ctx := t.Context()
	tx := testdb.Begin(t)
	repo := repository.NewWorkout(tx)
	bench := firstExercise(t, repository.NewExercise(tx), openapi.Chest)

	s, err := repo.CreateSession(ctx, repository.SessionInput{Date: jstDate(2033, 7, 1)})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	blocks, err := repo.ReplaceSessionBlocks(ctx, s.Id, blocksOf(bench.Id, bench.Id))
	if err != nil {
		t.Fatalf("ReplaceSessionBlocks: %v", err)
	}
	for i, b := range blocks {
		if _, err := repo.CreateSet(ctx, s.Id, repository.SetInput{
			ExerciseID: bench.Id, SessionExerciseID: &b.Id, SetNo: i + 1, WeightKg: 60, Reps: 8, RIR: ptr(2),
		}); err != nil {
			t.Fatalf("CreateSet: %v", err)
		}
	}

	last, err := repo.LastPerformance(ctx, bench.Id, nil)
	if err != nil {
		t.Fatalf("LastPerformance: %v", err)
	}
	if len(last.Sets) != 2 {
		t.Fatalf("セット = %d 件, want 2", len(last.Sets))
	}
	for i, set := range last.Sets {
		if !sameBlock(set.SessionExerciseId, &blocks[i].Id) {
			t.Errorf("sets[%d] の塊 = %v, want %v", i, set.SessionExerciseId, blocks[i].Id)
		}
	}
}

func sameBlock(got, want *uuid.UUID) bool {
	if got == nil || want == nil {
		return got == nil && want == nil
	}

	return *got == *want
}

func mustOnlySet(t *testing.T, repo *repository.Workout, sid uuid.UUID) uuid.UUID {
	t.Helper()

	s, err := repo.GetSession(t.Context(), sid)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if len(s.Sets) != 1 {
		t.Fatalf("セット = %d 件, want 1", len(s.Sets))
	}

	return s.Sets[0].Id
}
