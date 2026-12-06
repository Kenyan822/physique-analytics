package handler_test

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/handler"
)

type stubMemo struct {
	memo openapi.Memo
	put  *string
}

func (s *stubMemo) Get(context.Context) (openapi.Memo, error) { return s.memo, nil }

func (s *stubMemo) Put(_ context.Context, body string) (openapi.Memo, error) {
	s.put = &body
	now := time.Now()

	return openapi.Memo{Body: body, UpdatedAt: &now}, nil
}

func memoServer(m *stubMemo) http.Handler {
	srv := handler.New(stubPinger{}, &stubExercises{}, &stubWorkouts{},
		&stubTemplates{}, &stubSync{}, &stubTransfer{}, &stubBody{}, &stubMeals{}, &stubPlan{}, &stubSeries{},
		&stubMealSets{}, &stubContests{}, &stubBlood{}, &stubPhotos{}, &stubBlobs{})
	if m == nil {
		return handler.NewRouter(srv)
	}

	return handler.NewRouter(srv.WithMemo(m))
}

func TestGetMemo_返す(t *testing.T) {
	t.Parallel()

	rec := postJSON(t, memoServer(&stubMemo{memo: openapi.Memo{Body: "火木土"}}), http.MethodGet, "/v1/memo", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	var got openapi.Memo
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil || got.Body != "火木土" {
		t.Errorf("body = %s (%v)", rec.Body, err)
	}
}

// 置き場所が無い設定でも、画面が開けるように空で返す
func TestGetMemo_設定が無ければ空(t *testing.T) {
	t.Parallel()

	rec := postJSON(t, memoServer(nil), http.MethodGet, "/v1/memo", nil)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"body":""`) {
		t.Errorf("status = %d, body = %s", rec.Code, rec.Body)
	}
}

func TestPutMemo_保存する(t *testing.T) {
	t.Parallel()

	m := &stubMemo{}
	rec := postJSON(t, memoServer(m), http.MethodPut, "/v1/memo", map[string]string{"body": "懸垂 補助20→15"})
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	if m.put == nil || *m.put != "懸垂 補助20→15" {
		t.Errorf("保存した本文 = %v", m.put)
	}
}

// 上限は文字数で数える。バイト数だと日本語は 1/3 しか書けない
func TestPutMemo_上限を超えたら422(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		n    int
		want int
	}{{20000, http.StatusOK}, {20001, http.StatusUnprocessableEntity}} {
		m := &stubMemo{}
		rec := postJSON(t, memoServer(m), http.MethodPut, "/v1/memo", map[string]string{"body": strings.Repeat("あ", tc.n)})
		if rec.Code != tc.want {
			t.Errorf("%d 文字: status = %d, want %d", tc.n, rec.Code, tc.want)
		}
	}
}

func TestPutMemo_設定が無ければ422(t *testing.T) {
	t.Parallel()

	rec := postJSON(t, memoServer(nil), http.MethodPut, "/v1/memo", map[string]string{"body": "x"})
	if rec.Code != http.StatusUnprocessableEntity {
		t.Errorf("status = %d", rec.Code)
	}
}
