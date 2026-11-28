package mealagent

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
)

const cloudRunEndpoint = "https://run.googleapis.com"

// CloudRunJob は推定のジョブを Cloud Run Jobs で起動する（ADR-0019）。
//
// ジョブは推定待ちを全部片付けるので、どの下書きのために起動したかは渡さない。
// 認証は client の責務（Cloud Run のサービスアカウントの OAuth トークン）。
type CloudRunJob struct {
	// name は projects/<p>/locations/<r>/jobs/<job>
	name     string
	client   *http.Client
	endpoint string
}

// NewCloudRunJob は CloudRunJob を作る。
func NewCloudRunJob(name string, client *http.Client) *CloudRunJob {
	return &CloudRunJob{name: name, client: client, endpoint: cloudRunEndpoint}
}

// WithEndpoint は宛先を差し替える（テスト用）。
func (j *CloudRunJob) WithEndpoint(u string) *CloudRunJob {
	j.endpoint = strings.TrimSuffix(u, "/")

	return j
}

// Launch はジョブの実行を1回始める。終わるのは待たない。
func (j *CloudRunJob) Launch(ctx context.Context) error {
	u := j.endpoint + "/v2/" + j.name + ":run"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, u, strings.NewReader("{}"))
	if err != nil {
		return fmt.Errorf("リクエストを作れない: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")

	res, err := j.client.Do(req)
	if err != nil {
		return fmt.Errorf("ジョブを起動できない: %w", err)
	}
	defer func() { _ = res.Body.Close() }()
	if res.StatusCode/100 != 2 {
		b, _ := io.ReadAll(io.LimitReader(res.Body, 512))

		return fmt.Errorf("ジョブを起動できない: %d %s", res.StatusCode, b)
	}

	return nil
}
