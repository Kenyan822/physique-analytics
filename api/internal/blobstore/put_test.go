package blobstore_test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/Kenyan822/physique-analytics/api/internal/blobstore"
)

func TestPut_署名付きURLにPUTする(t *testing.T) {
	t.Parallel()

	var gotMethod, gotPath, gotType, gotBody string
	ts := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		gotMethod, gotPath, gotType, gotBody = r.Method, r.URL.Path, r.Header.Get("Content-Type"), string(b)
		// 署名付きURLで送っている（鍵そのものをヘッダに載せていない）
		if r.URL.Query().Get("X-Amz-Signature") == "" {
			w.WriteHeader(http.StatusForbidden)
		}
	}))
	t.Cleanup(ts.Close)

	cfg := config()
	cfg.Endpoint = strings.TrimPrefix(ts.URL, "https://")
	s := blobstore.NewR2(cfg).WithHTTPClient(ts.Client())

	if err := s.Put(t.Context(), "meals/2028-06-15/a.jpg", "image/jpeg", []byte("jpeg")); err != nil {
		t.Fatalf("Put: %v", err)
	}
	if gotMethod != http.MethodPut || gotPath != "/physique-photos/meals/2028-06-15/a.jpg" {
		t.Errorf("%s %s", gotMethod, gotPath)
	}
	if gotType != "image/jpeg" || gotBody != "jpeg" {
		t.Errorf("Content-Type = %q, body = %q", gotType, gotBody)
	}
}

func TestPut_失敗の応答はエラーにする(t *testing.T) {
	t.Parallel()

	ts := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusForbidden)
	}))
	t.Cleanup(ts.Close)

	cfg := config()
	cfg.Endpoint = strings.TrimPrefix(ts.URL, "https://")
	s := blobstore.NewR2(cfg).WithHTTPClient(ts.Client())

	if err := s.Put(t.Context(), "meals/a.jpg", "image/jpeg", []byte("x")); err == nil {
		t.Error("403 なのにエラーにならない")
	}
}

func TestGet_署名付きURLから取る(t *testing.T) {
	t.Parallel()

	ts := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Query().Get("X-Amz-Signature") == "" {
			w.WriteHeader(http.StatusForbidden)

			return
		}
		_, _ = w.Write([]byte("jpeg"))
	}))
	t.Cleanup(ts.Close)

	cfg := config()
	cfg.Endpoint = strings.TrimPrefix(ts.URL, "https://")
	got, err := blobstore.NewR2(cfg).WithHTTPClient(ts.Client()).Get(t.Context(), "meals/a.jpg")
	if err != nil || string(got) != "jpeg" {
		t.Errorf("got = %q, err = %v", got, err)
	}
}
