package mealagent_test

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/Kenyan822/physique-analytics/api/internal/mealagent"
)

func TestCloudRunJob_ジョブを実行する(t *testing.T) {
	t.Parallel()

	var gotMethod, gotPath string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotMethod, gotPath = r.Method, r.URL.Path
		_, _ = w.Write([]byte(`{"name":"operations/x"}`))
	}))
	t.Cleanup(ts.Close)

	l := mealagent.NewCloudRunJob("projects/p/locations/asia-northeast1/jobs/physique-meal-agent", ts.Client()).
		WithEndpoint(ts.URL)
	if err := l.Launch(t.Context()); err != nil {
		t.Fatalf("Launch: %v", err)
	}
	if gotMethod != http.MethodPost || gotPath != "/v2/projects/p/locations/asia-northeast1/jobs/physique-meal-agent:run" {
		t.Errorf("%s %s", gotMethod, gotPath)
	}
}

func TestCloudRunJob_失敗の応答はエラーにする(t *testing.T) {
	t.Parallel()

	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusForbidden)
	}))
	t.Cleanup(ts.Close)

	l := mealagent.NewCloudRunJob("projects/p/locations/r/jobs/j", ts.Client()).WithEndpoint(ts.URL)
	if err := l.Launch(t.Context()); err == nil {
		t.Error("403 なのにエラーにならない")
	}
}
