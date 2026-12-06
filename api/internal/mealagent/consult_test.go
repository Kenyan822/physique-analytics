package mealagent_test

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/mealagent"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
)

func ptr[T any](v T) *T { return &v }

// consultJob は「最初の相談に返事済み、続けて 1 通書いた」状態を作る
func consultJob(t *testing.T) *repository.ConsultJob {
	t.Helper()

	newID := uuid.New()
	ctx, err := json.Marshal(repository.ConsultContext{
		Remaining: &openapi.Macros{Kcal: 800, ProteinG: 40, FatG: 20, CarbG: 90},
		Target:    &openapi.Macros{Kcal: 2400, ProteinG: 180, FatG: 70, CarbG: 300},
		FoodItems: []repository.ConsultFood{{Name: "ホエイプロテイン", Qty: ptr("1杯"), ProteinG: ptr(float32(24))}},
	})
	if err != nil {
		t.Fatal(err)
	}

	return &repository.ConsultJob{
		Consult: openapi.MealConsult{
			Id:              uuid.New(),
			Date:            openapi_types.Date{Time: time.Date(2028, 6, 15, 0, 0, 0, 0, time.UTC)},
			PlaceCandidates: []string{"コンビニA 駅前店", "牛丼屋B"},
			Messages: []openapi.MealConsultMessage{
				{Id: uuid.New(), Role: openapi.MealConsultMessageRoleUser, Body: "夜ご飯どうしよう"},
				{Id: uuid.New(), Role: openapi.MealConsultMessageRoleAssistant, Body: "サラダチキンが良さそうです",
					Suggestions: &[]openapi.ConsultSuggestion{{Title: "コンビニA + プロテイン", Items: []openapi.ConsultSuggestionItem{
						{Name: "サラダチキン", Source: openapi.ConsultSourceChain},
					}}}},
				{Id: newID, Role: openapi.MealConsultMessageRoleUser, Body: "牛丼屋Bなら？"},
			},
		},
		Context:       ctx,
		NewMessageIDs: []uuid.UUID{newID},
	}
}

func TestBuildConsultPrompt_相談に要る情報を全部渡す(t *testing.T) {
	t.Parallel()

	got := mealagent.BuildConsultPrompt(consultJob(t))

	for _, want := range []string{
		"2028-06-15",                       // どの日の残りか
		"kcal 800", "P 40", "F 20", "C 90", // 残り
		"ホエイプロテイン", "1杯", "P 24", // 手持ち
		"コンビニA 駅前店", "牛丼屋B", // 近くの店
		"夜ご飯どうしよう", "サラダチキン", // これまでの会話と、前回の提案
		"（新しい）牛丼屋Bなら？", // 新しいメッセージを区別する
	} {
		if !strings.Contains(got, want) {
			t.Errorf("プロンプトに %q が無い:\n%s", want, got)
		}
	}
	if strings.Contains(got, "（新しい）夜ご飯どうしよう") {
		t.Errorf("前回渡したメッセージを新しい扱いにしている:\n%s", got)
	}
}

// 目標が決まっていない日は、残りが分からないと伝える（0 と区別する）
func TestBuildConsultPrompt_残りが無ければ分からないと伝える(t *testing.T) {
	t.Parallel()

	j := consultJob(t)
	j.Context = json.RawMessage(`{"foodItems":[]}`)

	got := mealagent.BuildConsultPrompt(j)
	if !strings.Contains(got, "分からない") || strings.Contains(got, "kcal 0") {
		t.Errorf("プロンプト:\n%s", got)
	}
}

func TestParseConsultResult(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name    string
		out     string
		wantErr string
	}{
		{"返事と提案", `{"reply":"牛丼屋Bならこれ","suggestions":[{"title":"牛丼屋B","items":[{"name":"牛皿","source":"chain"}],"total":{"kcal":300,"proteinG":20,"fatG":15,"carbG":10}}]}`, ""},
		{"提案なしでもよい（好みを聞き返す）", `{"reply":"甘いものと塩気、どちらがいいですか？","suggestions":[]}`, ""},
		{"返事が空", `{"reply":" ","suggestions":[]}`, "返事が空"},
		{"知らない出所", `{"reply":"x","suggestions":[{"title":"t","items":[{"name":"n","source":"shop"}],"total":{"kcal":0,"proteinG":0,"fatG":0,"carbG":0}}]}`, "出所"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			_, err := mealagent.ParseConsultResult([]byte(`{"is_error":false,"session_id":"s","structured_output":` + tt.out + `}`))
			switch {
			case tt.wantErr == "" && err != nil:
				t.Errorf("err = %v", err)
			case tt.wantErr != "" && (err == nil || !strings.Contains(err.Error(), tt.wantErr)):
				t.Errorf("err = %v, want %q", err, tt.wantErr)
			}
		})
	}
}

// **合計はモデルに計算させない。** 品目の値が揃っていれば足し直す
func TestParseConsultResult_合計を品目から足し直す(t *testing.T) {
	t.Parallel()

	out := `{"is_error":false,"structured_output":{"reply":"r","suggestions":[{"title":"t","items":[
		{"name":"サラダチキン","source":"chain","kcal":120,"proteinG":25,"fatG":1.5,"carbG":0.5},
		{"name":"プロテイン","source":"own","kcal":110,"proteinG":24,"fatG":1,"carbG":2}],
		"total":{"kcal":999,"proteinG":1,"fatG":1,"carbG":1}}]}}`

	got, err := mealagent.ParseConsultResult([]byte(out))
	if err != nil {
		t.Fatal(err)
	}
	var o mealagent.ConsultOutput
	if err := json.Unmarshal(got.Proposal, &o); err != nil {
		t.Fatal(err)
	}
	total := o.Suggestions[0].Total
	if total.Kcal != 230 || total.ProteinG != 49 || total.FatG != 2.5 || total.CarbG != 2.5 {
		t.Errorf("total = %+v", total)
	}
}

// float32 の足し算の誤差（24.1 + 4.7 + 5.1 + 24 = 57.899998）を保存しない。小数第 1 位で丸める
func TestParseConsultResult_合計を丸める(t *testing.T) {
	t.Parallel()

	out := `{"is_error":false,"structured_output":{"reply":"r","suggestions":[{"title":"t","items":[
		{"name":"a","source":"chain","kcal":114,"proteinG":24.1,"fatG":2.5,"carbG":0},
		{"name":"b","source":"chain","kcal":184,"proteinG":4.7,"fatG":2.6,"carbG":36.2},
		{"name":"c","source":"chain","kcal":185,"proteinG":5.1,"fatG":2.3,"carbG":37},
		{"name":"d","source":"own","kcal":110,"proteinG":24,"fatG":1,"carbG":2}],
		"total":{"kcal":0,"proteinG":0,"fatG":0,"carbG":0}}]}}`

	got, err := mealagent.ParseConsultResult([]byte(out))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(got.Proposal), `"proteinG":57.9}`) {
		t.Errorf("合計 = %s", got.Proposal)
	}
}

func TestClaudeArgs_相談は相談の指示と型を渡す(t *testing.T) {
	t.Parallel()

	args := mealagent.NewClaudeCLI(mealagent.ClaudeConfig{MCPConfig: "/etc/mcp.json"}).TaskArgs(mealagent.ConsultTask, "p")
	joined := strings.Join(args, "\x00")
	if !strings.Contains(joined, "--json-schema\x00"+mealagent.ConsultSchema) ||
		!strings.Contains(joined, "--system-prompt\x00"+mealagent.ConsultSystemPrompt) {
		t.Errorf("相談の指示と型が渡っていない: %v", args[:6])
	}
}

// --- ConsultRunner ---

type fakeConsultStore struct {
	jobs     []*repository.ConsultJob
	replies  map[uuid.UUID]string
	suggests map[uuid.UUID]json.RawMessage
	failed   map[uuid.UUID]string
}

func newFakeConsultStore(jobs ...*repository.ConsultJob) *fakeConsultStore {
	return &fakeConsultStore{jobs: jobs, replies: map[uuid.UUID]string{},
		suggests: map[uuid.UUID]json.RawMessage{}, failed: map[uuid.UUID]string{}}
}

func (s *fakeConsultStore) Claim(context.Context, time.Duration) (*repository.ConsultJob, error) {
	if len(s.jobs) == 0 {
		return nil, nil //nolint:nilnil // 返事待ちが無い
	}
	j := s.jobs[0]
	s.jobs = s.jobs[1:]

	return j, nil
}

func (s *fakeConsultStore) Finish(_ context.Context, j *repository.ConsultJob, reply string, suggestions json.RawMessage) error {
	s.replies[j.Consult.Id], s.suggests[j.Consult.Id] = reply, suggestions

	return nil
}

func (s *fakeConsultStore) Fail(_ context.Context, j *repository.ConsultJob, msg string) error {
	s.failed[j.Consult.Id] = msg

	return nil
}

type fakeConsultAgent struct {
	fail      bool
	gotTask   []bool
	gotSkills []bool
}

func (a *fakeConsultAgent) Run(_ context.Context, req mealagent.Request) (mealagent.Result, error) {
	a.gotTask = append(a.gotTask, req.Task != nil && req.Task.Schema == mealagent.ConsultSchema)
	_, err := os.Stat(filepath.Join(req.WorkDir, ".claude", "skills", "official-nutrition-table", "SKILL.md"))
	a.gotSkills = append(a.gotSkills, err == nil)
	if a.fail {
		return mealagent.Result{}, errors.New("タイムアウト")
	}

	return mealagent.Result{Proposal: json.RawMessage(`{"reply":"これがおすすめ","suggestions":[{"title":"t","items":[],"total":{"kcal":0,"proteinG":0,"fatG":0,"carbG":0}}]}`)}, nil
}

func TestConsultRunner_返事を書いて知らせる(t *testing.T) {
	t.Parallel()

	j := consultJob(t)
	store, agent, notifier := newFakeConsultStore(j), &fakeConsultAgent{}, &fakeNotifier{}

	n, err := mealagent.NewConsultRunner(store, agent, t.TempDir()).WithNotifier(notifier).Drain(t.Context())
	if err != nil || n != 1 {
		t.Fatalf("Drain = %d, %v", n, err)
	}
	if store.replies[j.Consult.Id] != "これがおすすめ" || !strings.Contains(string(store.suggests[j.Consult.Id]), `"title":"t"`) {
		t.Errorf("保存 = %q / %s", store.replies[j.Consult.Id], store.suggests[j.Consult.Id])
	}
	if len(agent.gotTask) != 1 || !agent.gotTask[0] || !agent.gotSkills[0] {
		t.Errorf("相談の型 = %v, スキル = %v", agent.gotTask, agent.gotSkills)
	}
	// **通知に中身を載せない**（外部のサーバを経由する）
	if len(notifier.got) != 1 || strings.Contains(notifier.got[0].Message, "これがおすすめ") {
		t.Errorf("通知 = %+v", notifier.got)
	}
}

func TestConsultRunner_失敗を残して次へ進む(t *testing.T) {
	t.Parallel()

	a, b := consultJob(t), consultJob(t)
	store := newFakeConsultStore(a, b)

	n, err := mealagent.NewConsultRunner(store, &fakeConsultAgent{fail: true}, t.TempDir()).Drain(t.Context())
	if err != nil || n != 2 {
		t.Fatalf("Drain = %d, %v", n, err)
	}
	if !strings.Contains(store.failed[a.Consult.Id], "タイムアウト") || store.failed[b.Consult.Id] == "" {
		t.Errorf("failed = %v", store.failed)
	}
}
