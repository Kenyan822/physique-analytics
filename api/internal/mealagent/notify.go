package mealagent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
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
// iOS は無料の署名で入れていてプッシュ通知が使えないので、通知アプリ（ntfy）を使う。
type Notifier interface {
	Notify(ctx context.Context, n Notice) error
}

const ntfyEndpoint = "https://ntfy.sh"

// Ntfy は ntfy のトピックに送る。
//
// **トピック名が実質の鍵。** 知っていれば誰でも購読できるので、推測できない長さにして
// Secret Manager に置く。本文に食事の中身を載せないのも、このため。
type Ntfy struct {
	topic    string
	client   *http.Client
	endpoint string
}

// NewNtfy は Ntfy を作る。
func NewNtfy(topic string, client *http.Client) *Ntfy {
	return &Ntfy{topic: topic, client: client, endpoint: ntfyEndpoint}
}

// WithEndpoint は宛先を差し替える（テスト用）。
func (n *Ntfy) WithEndpoint(u string) *Ntfy {
	n.endpoint = strings.TrimSuffix(u, "/")

	return n
}

// Notify は1件送る。
//
// **JSON で送る。** ntfy はタイトルをヘッダでも受けるが、ヘッダは ASCII しか通らず
// 日本語のタイトルが化ける。
func (n *Ntfy) Notify(ctx context.Context, notice Notice) error {
	body, err := json.Marshal(map[string]any{
		"topic":   n.topic,
		"title":   notice.Title,
		"message": notice.Message,
		"tags":    []string{"fork_and_knife"},
	})
	if err != nil {
		return fmt.Errorf("通知を組み立てられない: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, n.endpoint, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("リクエストを作れない: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")

	res, err := n.client.Do(req)
	if err != nil {
		return fmt.Errorf("通知を送れない: %w", err)
	}
	defer func() { _ = res.Body.Close() }()
	if res.StatusCode/100 != 2 {
		b, _ := io.ReadAll(io.LimitReader(res.Body, 512))

		return fmt.Errorf("通知を送れない: %d %s", res.StatusCode, b)
	}

	return nil
}
