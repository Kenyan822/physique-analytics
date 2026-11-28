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

func job(messages ...string) *repository.AgentJob {
	at := "12:30"
	j := &repository.AgentJob{Draft: repository.MealDraftRecord{
		Draft: openapi.MealDraft{
			Id:              uuid.New(),
			Date:            openapi_types.Date{Time: time.Date(2028, 6, 15, 0, 0, 0, 0, time.UTC)},
			At:              &at,
			PlaceCandidates: []string{"牛丼屋A 新宿店", "カフェB"},
			Photos: []openapi.MealDraftPhoto{
				{Position: 0, MimeType: "image/jpeg"}, {Position: 1, MimeType: "image/png"},
			},
		},
		PhotoKeys: []string{"meals/a.jpg", "meals/b.png"},
	}}
	for _, m := range messages {
		j.Draft.Draft.Messages = append(j.Draft.Draft.Messages, openapi.MealDraftMessage{Body: m})
		j.NewMessages = append(j.NewMessages, repository.AgentMessage{ID: uuid.New(), Body: m})
	}

	return j
}

func TestBuildPrompt_推定に要る情報を全部渡す(t *testing.T) {
	t.Parallel()

	got := mealagent.BuildPrompt(job("大盛り"), []string{"/w/photo-0.jpg", "/w/photo-1.png"})

	for _, want := range []string{
		"2028-06-15 12:30", // 食べた日時（新商品・改定の判断に使う）
		"牛丼屋A 新宿店", "カフェB", // 店の候補
		"写真0: /w/photo-0.jpg", "写真1: /w/photo-1.png", // 写真の番号とパス
		"大盛り", // 一言
	} {
		if !strings.Contains(got, want) {
			t.Errorf("プロンプトに %q が無い:\n%s", want, got)
		}
	}
	if strings.Contains(got, "前回の提案") {
		t.Error("初回なのに前回の提案に触れている")
	}
}

func TestBuildPrompt_修正のときは前回の提案と修正を渡す(t *testing.T) {
	t.Parallel()

	j := job("大盛り", "半分残した")
	// 1件目は前回の推定で渡し済み
	j.NewMessages = j.NewMessages[1:]
	place := "牛丼屋A"
	j.Draft.Draft.Proposal = &openapi.MealProposal{
		Place: &place, Items: []openapi.MealDraftItem{{Name: "牛めし 大盛"}}, Summary: "公式の表",
	}

	got := mealagent.BuildPrompt(j, []string{"/w/photo-0.jpg", "/w/photo-1.png"})

	if !strings.Contains(got, "前回の提案") || !strings.Contains(got, "牛めし 大盛") {
		t.Errorf("前回の提案が無い:\n%s", got)
	}
	if !strings.Contains(got, "（新しい修正）半分残した") {
		t.Errorf("新しい修正が区別されていない:\n%s", got)
	}
}

func TestProposalSchema_JSONとして読める(t *testing.T) {
	t.Parallel()

	var v map[string]any
	if err := json.Unmarshal([]byte(mealagent.ProposalSchema), &v); err != nil {
		t.Fatalf("スキーマが JSON でない: %v", err)
	}
}

func TestParseResult_構造化出力とセッションを取り出す(t *testing.T) {
	t.Parallel()

	out := `{"type":"result","is_error":false,"session_id":"s-1","total_cost_usd":0.2,
		"structured_output":{"place":"牛丼屋A","items":[{"name":"牛めし 大盛","kcal":911,"options":["大盛"]}],
		"photos":[{"position":0,"role":"dish","reading":"牛めし"}],"summary":"公式の表","confidence":"high"}}`

	got, err := mealagent.ParseResult([]byte(out))
	if err != nil {
		t.Fatalf("ParseResult: %v", err)
	}
	if got.SessionID != "s-1" {
		t.Errorf("SessionID = %q", got.SessionID)
	}
	var p openapi.MealProposal
	if err := json.Unmarshal(got.Proposal, &p); err != nil || p.Items[0].Name != "牛めし 大盛" {
		t.Errorf("Proposal = %s (%v)", got.Proposal, err)
	}
}

func TestParseResult_失敗を見分ける(t *testing.T) {
	t.Parallel()

	for name, out := range map[string]string{
		"エラー":      `{"is_error":true,"result":"rate limited","session_id":"s"}`,
		"構造化出力が無い": `{"is_error":false,"result":"text","session_id":"s"}`,
		"知らない役割":   `{"is_error":false,"session_id":"s","structured_output":{"items":[],"photos":[{"position":0,"role":"cat","reading":""}],"summary":""}}`,
		"JSON でない": `rate limited`,
	} {
		if _, err := mealagent.ParseResult([]byte(out)); err == nil {
			t.Errorf("%s: エラーにならない", name)
		}
	}
}

// --- Runner ---

type fakeStore struct {
	jobs     []*repository.AgentJob
	finished map[uuid.UUID]json.RawMessage
	failed   map[uuid.UUID]string
}

func (s *fakeStore) Claim(context.Context, time.Duration) (*repository.AgentJob, error) {
	if len(s.jobs) == 0 {
		return nil, nil
	}
	j := s.jobs[0]
	s.jobs = s.jobs[1:]

	return j, nil
}

func (s *fakeStore) Finish(_ context.Context, j *repository.AgentJob, p json.RawMessage, _ string) error {
	s.finished[j.Draft.Draft.Id] = p

	return nil
}

func (s *fakeStore) Fail(_ context.Context, j *repository.AgentJob, msg string) error {
	s.failed[j.Draft.Draft.Id] = msg

	return nil
}

type fakePhotos struct{}

func (fakePhotos) Get(_ context.Context, key string) ([]byte, error) { return []byte(key), nil }

type fakeAgent struct {
	fail      bool
	gotFiles  [][]string
	gotSkills []bool
}

func (a *fakeAgent) Run(_ context.Context, req mealagent.Request) (mealagent.Result, error) {
	// 公式の表を探す手順（スキル）が、作業ディレクトリに置かれているか
	_, err := os.Stat(filepath.Join(req.WorkDir, ".claude", "skills", "official-nutrition-table", "SKILL.md"))
	a.gotSkills = append(a.gotSkills, err == nil)

	// 写真が実際に置かれているかを、エージェントに渡る時点で確かめる
	var files []string
	for _, p := range req.PhotoPaths {
		b, err := os.ReadFile(p) //nolint:gosec // G304: Runner が t.TempDir() の下に置いたファイル
		if err != nil {
			return mealagent.Result{}, err
		}
		files = append(files, string(b))
	}
	a.gotFiles = append(a.gotFiles, files)
	if a.fail {
		return mealagent.Result{}, errors.New("タイムアウト")
	}

	return mealagent.Result{Proposal: json.RawMessage(`{"items":[],"photos":[],"summary":"ok"}`), SessionID: "s"}, nil
}

func TestDrain_推定待ちを全部片付ける(t *testing.T) {
	t.Parallel()

	a, b := job(), job()
	store := &fakeStore{jobs: []*repository.AgentJob{a, b},
		finished: map[uuid.UUID]json.RawMessage{}, failed: map[uuid.UUID]string{}}
	agent := &fakeAgent{}

	n, err := mealagent.NewRunner(store, fakePhotos{}, agent, t.TempDir()).Drain(t.Context())
	if err != nil {
		t.Fatalf("Drain: %v", err)
	}
	if n != 2 || len(store.finished) != 2 {
		t.Errorf("処理 = %d 件, 保存 = %d 件, want 2", n, len(store.finished))
	}
	if len(agent.gotFiles) != 2 || agent.gotFiles[0][1] != "meals/b.png" {
		t.Errorf("渡した写真 = %v, want R2 から取った中身を番号順に", agent.gotFiles)
	}
	// **公式の表を探す手順を、毎回エージェントに渡す**（#391）
	for i, ok := range agent.gotSkills {
		if !ok {
			t.Errorf("%d 件目: スキルが作業ディレクトリに無い", i+1)
		}
	}
}

func TestDrain_推定の失敗を残して次へ進む(t *testing.T) {
	t.Parallel()

	a := job()
	store := &fakeStore{jobs: []*repository.AgentJob{a},
		finished: map[uuid.UUID]json.RawMessage{}, failed: map[uuid.UUID]string{}}

	n, err := mealagent.NewRunner(store, fakePhotos{}, &fakeAgent{fail: true}, t.TempDir()).Drain(t.Context())
	if err != nil {
		t.Fatalf("Drain: %v", err)
	}
	if n != 1 || !strings.Contains(store.failed[a.Draft.Draft.Id], "タイムアウト") {
		t.Errorf("failed = %v", store.failed)
	}
}

func TestClaudeArgs_道具を絞る(t *testing.T) {
	t.Parallel()

	args := strings.Join(mealagent.NewClaudeCLI(mealagent.ClaudeConfig{MCPConfig: "/etc/mcp.json"}).Args("p"), " ")

	// Bash・Edit・Write を持たせない。Web から読んだ内容に指示が埋め込まれていても実行できない
	// Skill は公式の表を探す手順を読むため（#391）
	if !strings.Contains(args, "--tools Read,WebSearch,WebFetch,Skill ") {
		t.Errorf("組み込みの道具が絞られていない: %s", args)
	}
	for _, want := range []string{"--strict-mcp-config", "--mcp-config /etc/mcp.json", "--permission-mode dontAsk"} {
		if !strings.Contains(args, want) {
			t.Errorf("%q が無い", want)
		}
	}
}

func TestParseResult_質問を受け取る(t *testing.T) {
	t.Parallel()

	out := `{"is_error":false,"session_id":"s","structured_output":{"items":[{"name":"スターバックス ラテ","qty":"トール","kcal":223}],
		"photos":[],"summary":"標準で計算","confidence":"medium",
		"questions":[{"text":"ミルクを変えましたか？","choices":["通常のミルク","オーツミルク"]}]}}`

	got, err := mealagent.ParseResult([]byte(out))
	if err != nil {
		t.Fatalf("ParseResult: %v", err)
	}
	var p openapi.MealProposal
	if err := json.Unmarshal(got.Proposal, &p); err != nil {
		t.Fatal(err)
	}
	if p.Questions == nil || len(*p.Questions) != 1 || (*(*p.Questions)[0].Choices)[1] != "オーツミルク" {
		t.Errorf("Questions = %+v", p.Questions)
	}
}

func TestBuildPrompt_写真が無ければ一言から推定すると伝える(t *testing.T) {
	t.Parallel()

	j := job("吉野家のチゲ鍋定食食った")
	j.Draft.Draft.Photos, j.Draft.PhotoKeys = nil, nil

	got := mealagent.BuildPrompt(j, nil)

	if !strings.Contains(got, "写真なし") || !strings.Contains(got, "吉野家のチゲ鍋定食食った") {
		t.Errorf("プロンプト:\n%s", got)
	}
}
