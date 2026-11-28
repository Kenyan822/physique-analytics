// Command server は physique-analytics の API サーバ。
package main

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"golang.org/x/oauth2"
	"golang.org/x/oauth2/google"

	"github.com/Kenyan822/physique-analytics/api/internal/auth"
	"github.com/Kenyan822/physique-analytics/api/internal/blobstore"
	"github.com/Kenyan822/physique-analytics/api/internal/config"
	"github.com/Kenyan822/physique-analytics/api/internal/database"
	"github.com/Kenyan822/physique-analytics/api/internal/handler"
	"github.com/Kenyan822/physique-analytics/api/internal/mealagent"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/vision"
)

func main() {
	// Cloud Logging は JSON のログを構造化して取り込む
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))

	if err := run(); err != nil {
		slog.Error("起動に失敗", slog.Any("error", err))
		os.Exit(1)
	}
}

func run() error {
	// SIGTERM は Cloud Run がインスタンスを止めるときに送ってくる
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	cfg, err := config.Load(os.LookupEnv)
	if err != nil {
		return err
	}

	pool, err := database.Open(ctx, database.Config{
		DSN:      cfg.DatabaseURL,
		MaxConns: cfg.DatabaseMaxConns,
	})
	if err != nil {
		return err
	}
	defer pool.Close()

	r2 := blobstore.NewR2(blobstore.Config{
		AccountID:       cfg.R2AccountID,
		Bucket:          cfg.R2Bucket,
		AccessKeyID:     cfg.R2AccessKeyID,
		SecretAccessKey: cfg.R2SecretAccessKey,
	})

	// NewRouter は http.Handler を返す。認証ミドルウェアで包み直すので再代入する
	h := handler.NewRouter(handler.New(
		pool,
		repository.NewExercise(pool.DB()),
		repository.NewWorkout(pool.DB()),
		repository.NewTemplate(pool.DB()),
		repository.NewSync(pool.DB()),
		repository.NewTransfer(pool.DB()),
		repository.NewBody(pool.DB()),
		repository.NewMeal(pool.DB()),
		repository.NewPlan(pool.DB()),
		repository.NewAnalysis(pool.DB()),
		repository.NewMealSet(pool.DB()),
		repository.NewContest(pool.DB()),
		repository.NewBloodTest(pool.DB()),
		// 推定は任意。未設定なら 503 を返すだけで、課金は発生しない
		visionClient(ctx, cfg),
		repository.NewPhoto(pool.DB()),
		// 写真も任意。未設定なら 503 を返すだけ
		r2,
	).
		WithManualTargets(repository.NewManualTargets(pool.DB())).
		WithFoodItems(repository.NewFoodItem(pool.DB())).
		WithRoutines(repository.NewRoutine(pool.DB())).
		WithStreaks(repository.NewStreak(pool.DB())).
		WithDays(repository.NewDay(pool.DB())).
		// 推定のジョブは任意。未設定なら下書きは推定待ちのまま残る
		WithMealDrafts(repository.NewMealDraft(pool.DB()), r2, mealAgentLauncher(ctx, cfg)))

	if cfg.AuthDisabled {
		// ローカル開発専用。本番でこのログが出ていたら設定ミス
		slog.Warn("認証が無効になっている。ローカル開発以外では使わない")
	} else {
		// /health は openapi.yaml で security: [] になっている。
		// keepalive と Cloud Run のスモークテストが叩くため
		v := auth.NewVerifier(cfg.SupabaseJWKSURL, cfg.AllowedUserIDs...)
		if !v.Allowlisted() {
			// **JWT の検証だけでは所有者を区別できない。** Supabase の
			// サインアップが開いていれば、登録した人は誰でも有効なトークンを持てる（#51）。
			// 未設定なら開けておくのではなく閉じる（#152）
			slog.Error("ALLOWED_USER_IDS が未設定。/health 以外はすべて 401 になる",
				"対処", "Supabase の auth.users から自分の id を取り、ALLOWED_USER_IDS に設定する")
		}
		h = auth.Middleware(v, "/health")(h)
	}

	srv := &http.Server{
		Addr:    net.JoinHostPort("", strconv.Itoa(cfg.Port)),
		Handler: h,
		// ヘッダを送り切らない接続にワーカーを占有させない
		ReadHeaderTimeout: 10 * time.Second,
	}

	errCh := make(chan error, 1)
	go func() {
		slog.Info("起動", slog.Int("port", cfg.Port))
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
	}()

	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
		slog.Info("終了シグナルを受け取った。処理中のリクエストを待つ")
	}

	// Cloud Run は SIGTERM の 10 秒後に強制終了する。それより短く切り上げる
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	return srv.Shutdown(shutdownCtx)
}

// mealAgentLauncher は推定のジョブを起動するものを返す。未設定なら nil（起動しない）。
//
// **戻り値を handler.AgentLauncher にする。** *mealagent.CloudRunJob の nil を返すと、
// インターフェースとしては nil にならず、呼んだ先で落ちる。
func mealAgentLauncher(ctx context.Context, cfg config.Config) handler.AgentLauncher {
	if cfg.MealAgentJob == "" {
		return nil
	}
	ts, err := google.DefaultTokenSource(ctx, vertexScope)
	if err != nil {
		slog.Warn("ジョブを起動する認証情報が取れない。下書きは推定待ちのまま残る", slog.Any("error", err))

		return nil
	}

	return mealagent.NewCloudRunJob(cfg.MealAgentJob, oauth2.NewClient(ctx, ts))
}

// vertexScope は Vertex AI を呼ぶのに要るスコープ。
const vertexScope = "https://www.googleapis.com/auth/cloud-platform"

// visionClient は写真からの推定のクライアントを作る（要件 N-06）。
//
// **API キーを持たない。** Cloud Run のサービスアカウント（ADC）で署名する。
// 手元で gcloud にログインしていない等で認証情報が取れないときは、
// **ProjectID を立てずに「使えない」状態にする。** そのまま呼びに行かせると
// 401 になり、利用者には「推定できなかった」としか見えない。
// 起動は止めない（推定以外は動く）。
func visionClient(ctx context.Context, cfg config.Config) *vision.Client {
	vc := vision.Config{Model: cfg.VisionModel, Endpoint: cfg.VisionEndpoint}
	if cfg.VisionProjectID == "" {
		return vision.NewClient(vc, nil)
	}

	ts, err := google.DefaultTokenSource(ctx, vertexScope)
	if err != nil {
		slog.Warn("推定の認証情報が取れない。写真からの推定は使えない", slog.Any("error", err))

		return vision.NewClient(vc, nil)
	}
	vc.ProjectID = cfg.VisionProjectID

	return vision.NewClient(vc, oauth2.NewClient(ctx, ts))
}
