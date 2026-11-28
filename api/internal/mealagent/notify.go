package mealagent

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
)

// Notice は利用者への知らせ。
//
// **食事の中身（品名・kcal・店）を載せない。** 通知は外部のサーバを経由する（#393）。
type Notice struct {
	Title   string
	Message string
}

// Notifier は推定が終わったことを知らせる。
//
// iOS は無料の署名で入れていてプッシュ通知が使えないので、通知アプリ（Pushover）を使う。
type Notifier interface {
	Notify(ctx context.Context, n Notice) error
}

const pushoverEndpoint = "https://api.pushover.net/1/messages.json"

// Pushover は通知を送る（#399）。
//
// ntfy の公開サーバは送信元の IP ごとに上限があり、Cloud Run の共有の IP では他の利用者に
// 使い切られて届かなかった。Pushover はアプリのトークンごとに数える。
type Pushover struct {
	token    string
	user     string
	client   *http.Client
	endpoint string
}

// NewPushover は Pushover を作る。token はアプリのトークン、user は受け取る人のユーザーキー。
func NewPushover(token, user string, client *http.Client) *Pushover {
	return &Pushover{token: token, user: user, client: client, endpoint: pushoverEndpoint}
}

// WithEndpoint は宛先を差し替える（テスト用）。
func (p *Pushover) WithEndpoint(u string) *Pushover {
	p.endpoint = u

	return p
}

// Notify は1件送る。
func (p *Pushover) Notify(ctx context.Context, notice Notice) error {
	form := url.Values{
		"token":   {p.token},
		"user":    {p.user},
		"title":   {notice.Title},
		"message": {notice.Message},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, p.endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return fmt.Errorf("リクエストを作れない: %w", err)
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")

	res, err := p.client.Do(req)
	if err != nil {
		return fmt.Errorf("通知を送れない: %w", err)
	}
	defer func() { _ = res.Body.Close() }()

	var body struct {
		Status int      `json:"status"`
		Errors []string `json:"errors"`
	}
	_ = json.NewDecoder(io.LimitReader(res.Body, 4096)).Decode(&body)
	if res.StatusCode/100 != 2 || body.Status != 1 {
		// **理由（errors）だけを返す。** 応答の本文を丸ごと載せると、キーが混ざることがある
		return fmt.Errorf("通知を送れない: %d %s", res.StatusCode, strings.Join(body.Errors, "; "))
	}

	return nil
}
