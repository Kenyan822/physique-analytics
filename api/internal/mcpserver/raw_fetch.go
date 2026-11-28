package mcpserver

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

// --- 生のまま読む道具（#395） ---
//
// WebFetch は中身を要約して返すので、JavaScript の中の取得先（JSON・API の URL）が消える。
// 値を JavaScript で表示しているサイト（成分表の JSON を裏で読む作り）では、表の枠しか見えない。
// ページ・スクリプト・JSON を要約せずに返し、指定した語の前後だけを抜き出せるようにする。

const (
	// maxRawBytes は読む上限。メニュー全体の JSON で 400KB 程度だった
	maxRawBytes = 10 << 20
	// maxRawText は語を指定しないときに返す先頭の文字数
	maxRawText = 20_000
	// rawSnippet は語の前後に付ける文字数
	rawSnippet = 400
	// maxRawMatches は1回で返す一致の数
	maxRawMatches = 20
)

type fetchRawIn struct {
	URL  string   `json:"url" jsonschema:"開く URL（http / https）"`
	Find []string `json:"find,omitempty" jsonschema:"探す語。指定すると、本文の代わりに各語の前後だけを返す（大きな JSON や JavaScript から必要な所だけ取る）"`
}

type rawMatch struct {
	Find    string `json:"find"`
	Offset  int    `json:"offset" jsonschema:"本文の先頭からの文字数"`
	Snippet string `json:"snippet"`
}

type fetchRawOut struct {
	Status      int        `json:"status"`
	ContentType string     `json:"contentType"`
	Length      int        `json:"length" jsonschema:"本文のバイト数"`
	Text        string     `json:"text,omitempty" jsonschema:"find を指定しないときの本文の先頭"`
	Truncated   bool       `json:"truncated" jsonschema:"本文を途中で切ったか"`
	Matches     []rawMatch `json:"matches,omitempty"`
}

func fetchRaw(ctx context.Context, client *http.Client, in fetchRawIn) (fetchRawOut, error) {
	u, err := url.Parse(strings.TrimSpace(in.URL))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return fetchRawOut{}, fmt.Errorf("http か https の URL を指定する: %q", in.URL)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return fetchRawOut{}, fmt.Errorf("リクエストを作れない: %w", err)
	}
	// ブラウザと同じ形で頼む。API によっては Accept が無いと HTML を返す
	req.Header.Set("User-Agent", "Mozilla/5.0 (compatible; physique-meal-agent)")
	req.Header.Set("Accept", "application/json, text/html, */*")

	res, err := client.Do(req)
	if err != nil {
		return fetchRawOut{}, fmt.Errorf("開けない: %w", err)
	}
	defer func() { _ = res.Body.Close() }()

	body, err := io.ReadAll(io.LimitReader(res.Body, maxRawBytes+1))
	if err != nil {
		return fetchRawOut{}, fmt.Errorf("読めない: %w", err)
	}
	out := fetchRawOut{
		Status: res.StatusCode, ContentType: res.Header.Get("Content-Type"),
		Length: len(body), Truncated: len(body) > maxRawBytes,
	}
	if strings.Contains(out.ContentType, "pdf") {
		// PDF は文字として読めない。WebFetch で保存して Read で読む（スキルの手順）
		out.Text = "PDF。WebFetch で開いて保存されたファイルを Read で読む"

		return out, nil
	}

	text := strings.ToValidUTF8(string(body), "")
	if len(in.Find) == 0 {
		runes := []rune(text)
		if len(runes) > maxRawText {
			out.Text, out.Truncated = string(runes[:maxRawText]), true
		} else {
			out.Text = text
		}

		return out, nil
	}

	out.Matches = findSnippets(text, in.Find)

	return out, nil
}

// findSnippets は各語の前後を返す。位置は文字数で数える（日本語でも区切りが崩れない）。
func findSnippets(text string, finds []string) []rawMatch {
	out := make([]rawMatch, 0, 4)
	for _, f := range finds {
		f = strings.TrimSpace(f)
		if f == "" {
			continue
		}
		from := 0
		for len(out) < maxRawMatches {
			i := strings.Index(text[from:], f)
			if i < 0 {
				break
			}
			at := from + i
			start, end := max(0, at-rawSnippet), min(len(text), at+len(f)+rawSnippet)
			// バイトの位置が文字の途中なら、文字の境目まで寄せる
			for start > 0 && !utf8.RuneStart(text[start]) {
				start--
			}
			for end < len(text) && !utf8.RuneStart(text[end]) {
				end++
			}
			out = append(out, rawMatch{Find: f, Offset: utf8.RuneCountInString(text[:at]), Snippet: text[start:end]})
			from = at + len(f)
		}
	}

	return out
}

// guardedClient は内部のアドレスに繋がないクライアント。
//
// **接続する直前に相手の IP を見る。** URL のホスト名を事前に引いて確かめるだけだと、
// 確かめた後に DNS の答えを変えられる（DNS rebinding）。リダイレクトの先も同じ経路を通る。
func guardedClient() *http.Client {
	dialer := &net.Dialer{
		Timeout: 10 * time.Second,
		Control: func(_, address string, _ syscall.RawConn) error {
			host, _, err := net.SplitHostPort(address)
			if err != nil {
				return err
			}
			if ip := net.ParseIP(host); ip == nil || blockedIP(ip) {
				return fmt.Errorf("内部のアドレスには繋がない: %s", host)
			}

			return nil
		},
	}
	transport := &http.Transport{
		DialContext:         dialer.DialContext,
		TLSHandshakeTimeout: 10 * time.Second,
		// 環境変数のプロキシを使わない。プロキシ経由だと相手の IP を確かめられない
		Proxy: nil,
	}

	return &http.Client{
		Transport: transport,
		Timeout:   30 * time.Second,
		CheckRedirect: func(_ *http.Request, via []*http.Request) error {
			if len(via) >= 5 {
				return errors.New("リダイレクトが多すぎる")
			}

			return nil
		},
	}
}

// sharedAddressSpace は 100.64.0.0/10（RFC 6598）。クラウドの内部で使われることがある
var sharedAddressSpace = &net.IPNet{IP: net.IPv4(100, 64, 0, 0), Mask: net.CIDRMask(10, 32)}

// blockedIP は繋いではいけない宛先か。
func blockedIP(ip net.IP) bool {
	return ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() ||
		ip.IsInterfaceLocalMulticast() || ip.IsMulticast() || ip.IsUnspecified() || sharedAddressSpace.Contains(ip)
}
