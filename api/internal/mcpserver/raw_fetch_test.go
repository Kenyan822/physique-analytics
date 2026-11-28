package mcpserver

import (
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestFetchRaw_指定した語の前後だけ返す(t *testing.T) {
	big := strings.Repeat("x", 50_000) + `{"name":"ミラノ風ドリア","calorie":"558"}` + strings.Repeat("y", 50_000)
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(big))
	}))
	t.Cleanup(ts.Close)

	// テストのサーバは 127.0.0.1 なので、内部宛ての制限が無いクライアントで呼ぶ
	got, err := fetchRaw(t.Context(), ts.Client(), fetchRawIn{URL: ts.URL, Find: []string{"ミラノ風ドリア"}})
	if err != nil {
		t.Fatalf("fetchRaw: %v", err)
	}
	if len(got.Matches) != 1 || !strings.Contains(got.Matches[0].Snippet, `"calorie":"558"`) {
		t.Errorf("Matches = %+v", got.Matches)
	}
	// 400KB の JSON を丸ごと返すと文脈を食い潰す。語を指定したら本文は返さない
	if got.Text != "" {
		t.Errorf("Text = %d 文字, want 空", len(got.Text))
	}
	if got.Length != len(big) {
		t.Errorf("Length = %d, want %d", got.Length, len(big))
	}
}

func TestFetchRaw_語が無ければ先頭を返す(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`<script src="/static/index.js"></script>` + strings.Repeat("z", 100_000)))
	}))
	t.Cleanup(ts.Close)

	got, err := fetchRaw(t.Context(), ts.Client(), fetchRawIn{URL: ts.URL})
	if err != nil {
		t.Fatalf("fetchRaw: %v", err)
	}
	if !strings.HasPrefix(got.Text, `<script src="/static/index.js">`) || len([]rune(got.Text)) > maxRawText {
		t.Errorf("Text の先頭 = %.40q, 長さ = %d", got.Text, len([]rune(got.Text)))
	}
	if !got.Truncated {
		t.Error("切り詰めたのに Truncated が false")
	}
}

func TestFetchRaw_httpとhttps以外は弾く(t *testing.T) {
	for _, u := range []string{"file:///etc/passwd", "gopher://example.com/", "ftp://example.com/"} {
		if _, err := fetchRaw(t.Context(), http.DefaultClient, fetchRawIn{URL: u}); err == nil {
			t.Errorf("%s: 弾かれない", u)
		}
	}
}

func TestGuardedClient_内部のアドレスには繋がない(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("内部"))
	}))
	t.Cleanup(ts.Close)

	// Cloud Run のメタデータサーバ（169.254.169.254）や同じネットワークの内部サービスに
	// エージェントを経由して届かないようにする。Web のページに指示が埋め込まれていても
	client := guardedClient()
	for _, u := range []string{ts.URL, "http://169.254.169.254/computeMetadata/v1/", "http://[::1]:1/", "http://10.0.0.1/"} {
		if _, err := fetchRaw(t.Context(), client, fetchRawIn{URL: u}); err == nil {
			t.Errorf("%s: 繋がってしまう", u)
		}
	}
}

func TestBlockedIP(t *testing.T) {
	for ip, want := range map[string]bool{
		"127.0.0.1": true, "::1": true, "169.254.169.254": true, "10.1.2.3": true,
		"172.16.0.1": true, "192.168.1.1": true, "fd00::1": true, "0.0.0.0": true,
		"100.64.0.1": true, // Cloud Run の内部でも使われうる共有アドレス
		"8.8.8.8":    false, "13.107.42.14": false,
	} {
		if got := blockedIP(net.ParseIP(ip)); got != want {
			t.Errorf("blockedIP(%s) = %v, want %v", ip, got, want)
		}
	}
}
