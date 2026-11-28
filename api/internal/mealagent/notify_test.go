package mealagent_test

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/Kenyan822/physique-analytics/api/internal/mealagent"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
)

func TestPushover_メッセージを送る(t *testing.T) {
	t.Parallel()

	var got url.Values
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		got = r.PostForm
		_, _ = w.Write([]byte(`{"status":1,"request":"x"}`))
	}))
	t.Cleanup(ts.Close)

	n := mealagent.NewPushover("app-token", "user-key", ts.Client()).WithEndpoint(ts.URL)
	if err := n.Notify(t.Context(), mealagent.Notice{Title: "食事の提案ができました", Message: "確認待ちを見る"}); err != nil {
		t.Fatalf("Notify: %v", err)
	}
	if got.Get("token") != "app-token" || got.Get("user") != "user-key" || got.Get("title") != "食事の提案ができました" {
		t.Errorf("送った中身 = %v", got)
	}
}

func TestPushover_失敗の応答はエラーにする(t *testing.T) {
	t.Parallel()

	// Pushover は失敗を 4xx と status:0 で返す。中身にキーが含まれうるので、エラー文に本文を丸ごと載せない
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte(`{"user":"invalid","errors":["user identifier is invalid"],"status":0}`))
	}))
	t.Cleanup(ts.Close)

	n := mealagent.NewPushover("t", "u", ts.Client()).WithEndpoint(ts.URL)
	err := n.Notify(t.Context(), mealagent.Notice{Title: "x"})
	if err == nil || !strings.Contains(err.Error(), "user identifier is invalid") {
		t.Errorf("err = %v, want 理由つきのエラー", err)
	}
}

type fakeNotifier struct {
	got []mealagent.Notice
	err error
}

func (f *fakeNotifier) Notify(_ context.Context, n mealagent.Notice) error {
	f.got = append(f.got, n)

	return f.err
}

func TestDrain_終わったら知らせる(t *testing.T) {
	t.Parallel()

	ok, ng := job(), job()
	store := &fakeStore{jobs: []*repository.AgentJob{ok, ng},
		finished: map[uuid.UUID]json.RawMessage{}, failed: map[uuid.UUID]string{}}
	agent := &failSecond{}
	notifier := &fakeNotifier{}

	if _, err := mealagent.NewRunner(store, fakePhotos{}, agent, t.TempDir()).WithNotifier(notifier).Drain(t.Context()); err != nil {
		t.Fatalf("Drain: %v", err)
	}
	if len(notifier.got) != 2 {
		t.Fatalf("通知 = %d 件, want 2", len(notifier.got))
	}
	if !strings.Contains(notifier.got[0].Title, "提案") || !strings.Contains(notifier.got[1].Title, "失敗") {
		t.Errorf("通知 = %+v", notifier.got)
	}
	// **食事の中身を載せない。** 通知は外部のサーバを経由する
	for _, n := range notifier.got {
		if strings.Contains(n.Title+n.Message, "牛めし") || strings.Contains(n.Title+n.Message, "kcal") {
			t.Errorf("通知に食事の中身がある: %+v", n)
		}
	}
}

func TestDrain_通知に失敗しても推定は成功のまま(t *testing.T) {
	t.Parallel()

	a := job()
	store := &fakeStore{jobs: []*repository.AgentJob{a},
		finished: map[uuid.UUID]json.RawMessage{}, failed: map[uuid.UUID]string{}}

	n, err := mealagent.NewRunner(store, fakePhotos{}, &fakeAgent{}, t.TempDir()).
		WithNotifier(&fakeNotifier{err: errors.New("通知できない")}).Drain(t.Context())
	if err != nil || n != 1 || len(store.finished) != 1 {
		t.Errorf("n = %d, err = %v, finished = %d", n, err, len(store.finished))
	}
}

// failSecond は 2 件目だけ失敗する。
type failSecond struct{ n int }

func (a *failSecond) Run(_ context.Context, _ mealagent.Request) (mealagent.Result, error) {
	a.n++
	if a.n == 2 {
		return mealagent.Result{}, errors.New("タイムアウト")
	}

	return mealagent.Result{Proposal: json.RawMessage(`{"items":[{"name":"牛めし","kcal":670}],"photos":[],"summary":"ok"}`), SessionID: "s"}, nil
}
