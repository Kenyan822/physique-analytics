package handler

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"mime/multipart"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/timeutil"
)

const (
	// maxDraftPhotos は1件の下書きに付けられる写真の枚数。
	// 料理・食後・レシート・成分表示を撮っても収まる数
	maxDraftPhotos = 8

	// maxDraftPhotoBytes は1枚の上限。端末で縮小済み（数百 KB）なので余裕がある
	maxDraftPhotoBytes = 8 << 20

	maxDraftNoteLength = 1000
	maxDraftPlaces     = 10
	maxDraftPlaceLen   = 100
)

// draftMimeTypes は受け付ける画像形式。**エージェント（Claude）が読める形式に限る。**
// HEIC は読めないので、受け付けるとエージェントの段階で黙って失敗する。
// iOS は送る前に JPEG に縮小している
var draftMimeTypes = map[string]bool{
	"image/jpeg": true, "image/png": true, "image/webp": true, "image/gif": true,
}

// MealDraftRepository は食事の下書きへのアクセス（要件 N-06 / ADR-0019）。
type MealDraftRepository interface {
	Create(ctx context.Context, in repository.MealDraftInput) (repository.MealDraftRecord, error)
	Get(ctx context.Context, id uuid.UUID) (repository.MealDraftRecord, error)
	ListOpen(ctx context.Context) ([]repository.MealDraftRecord, error)
	AddMessage(ctx context.Context, id uuid.UUID, body string) (repository.MealDraftRecord, error)
	Discard(ctx context.Context, id uuid.UUID) error
	Confirm(ctx context.Context, id uuid.UUID, items []repository.MealInput) ([]openapi.Meal, error)
}

// PhotoUploader は API が受け取った写真を置き場に書く。
//
// 身体写真は署名付きURLで直接上げさせるが（ADR-0008）、食事の写真は縮小済みで小さく、
// 下書きと同時に作りたいので API を経由させる。
type PhotoUploader interface {
	Put(ctx context.Context, key, mimeType string, body []byte) error
}

// AgentLauncher はエージェントのジョブを起動する（ADR-0019）。
//
// ジョブは下書きを指定せず、**推定待ちを全部片付ける。** 起動に失敗しても、
// 次に起動したジョブが拾う。
type AgentLauncher interface {
	Launch(ctx context.Context) error
}

// WithMealDrafts は食事の下書きを差す。launcher は nil でよい（推定は手で回す）。
func (s *Server) WithMealDrafts(r MealDraftRepository, u PhotoUploader, l AgentLauncher) *Server {
	s.mealDrafts, s.uploader, s.launcher = r, u, l

	return s
}

// ListMealDrafts は確認待ちの下書きを返す。
func (s *Server) ListMealDrafts(ctx context.Context, _ openapi.ListMealDraftsRequestObject) (openapi.ListMealDraftsResponseObject, error) {
	if s.mealDrafts == nil {
		return openapi.ListMealDrafts200JSONResponse{Items: []openapi.MealDraft{}}, nil
	}

	recs, err := s.mealDrafts.ListOpen(ctx)
	if err != nil {
		return nil, err
	}

	out := make([]openapi.MealDraft, len(recs))
	for i, r := range recs {
		out[i] = s.withDraftURLs(r)
	}

	return openapi.ListMealDrafts200JSONResponse{Items: out}, nil
}

// CreateMealDraft は写真と一言から下書きを作り、推定を始める。
func (s *Server) CreateMealDraft(ctx context.Context, req openapi.CreateMealDraftRequestObject) (openapi.CreateMealDraftResponseObject, error) {
	if s.mealDrafts == nil {
		return draftUnavailable(), nil
	}
	if req.Body == nil {
		return draftFailed("photos", "リクエストボディが無い"), nil
	}

	form, err := readDraftForm(req.Body)
	if err != nil {
		return draftFailed(form.field, err.Error()), nil
	}
	// 写真を置くときだけ置き場が要る。一言だけの下書きは置き場が無くても作れる（#402）
	if len(form.photos) > 0 && (s.uploader == nil || s.blobs == nil || !s.blobs.Enabled()) {
		return draftUnavailable(), nil
	}

	eaten := timeutil.Now()
	if form.takenAt != nil {
		eaten = form.takenAt.In(timeutil.JST)
	}
	date := openapi_types.Date{Time: timeutil.StartOfDay(eaten)}
	at := eaten.Format("15:04")

	in := repository.MealDraftInput{
		Date: date, At: &at, Places: form.places, Note: form.note,
		Photos: make([]repository.MealDraftPhotoInput, len(form.photos)),
	}
	// 1枚ずつ置く。途中で失敗したら下書きは作らない（置いた写真は参照されないまま残るが、
	// 下書きが中途半端に残るよりよい）
	for i, p := range form.photos {
		key := fmt.Sprintf("meals/%s/%s%s", date.Format("2006-01-02"), uuid.NewString(), extensionOf(p.mimeType))
		if err := s.uploader.Put(ctx, key, p.mimeType, p.body); err != nil {
			return nil, fmt.Errorf("写真を置けない: %w", err)
		}
		in.Photos[i] = repository.MealDraftPhotoInput{Key: key, MimeType: p.mimeType, TakenAt: form.takenAt}
	}

	rec, err := s.mealDrafts.Create(ctx, in)
	if err != nil {
		return nil, err
	}
	s.launchAgent(ctx)

	return openapi.CreateMealDraft201JSONResponse(s.withDraftURLs(rec)), nil
}

// GetMealDraft は下書きを返す。
func (s *Server) GetMealDraft(ctx context.Context, req openapi.GetMealDraftRequestObject) (openapi.GetMealDraftResponseObject, error) {
	if s.mealDrafts == nil {
		return openapi.GetMealDraft404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	}

	rec, err := s.mealDrafts.Get(ctx, req.DraftId)
	if repository.IsNotFound(err) {
		return openapi.GetMealDraft404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	}
	if err != nil {
		return nil, err
	}

	return openapi.GetMealDraft200JSONResponse(s.withDraftURLs(rec)), nil
}

// DiscardMealDraft は下書きを破棄する。
func (s *Server) DiscardMealDraft(ctx context.Context, req openapi.DiscardMealDraftRequestObject) (openapi.DiscardMealDraftResponseObject, error) {
	if s.mealDrafts == nil {
		return openapi.DiscardMealDraft404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	}

	err := s.mealDrafts.Discard(ctx, req.DraftId)
	switch {
	case repository.IsNotFound(err):
		return openapi.DiscardMealDraft404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	case repository.IsConflict(err):
		return openapi.DiscardMealDraft409ApplicationProblemPlusJSONResponse{
			ConflictApplicationProblemPlusJSONResponse: openapi.ConflictApplicationProblemPlusJSONResponse(
				problem(409, "記録済みの下書きは破棄できない", "記録を消すなら食事の方を削除する")),
		}, nil
	case err != nil:
		return nil, err
	}

	return openapi.DiscardMealDraft204Response{}, nil
}

// AddMealDraftMessage は一言・修正を足して推定し直す。
func (s *Server) AddMealDraftMessage(ctx context.Context, req openapi.AddMealDraftMessageRequestObject) (openapi.AddMealDraftMessageResponseObject, error) {
	if s.mealDrafts == nil {
		return openapi.AddMealDraftMessage404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	}
	body := ""
	if req.Body != nil {
		body = strings.TrimSpace(req.Body.Body)
	}
	if body == "" || len([]rune(body)) > maxDraftNoteLength {
		return openapi.AddMealDraftMessage422ApplicationProblemPlusJSONResponse{
			ValidationFailedApplicationProblemPlusJSONResponse: openapi.ValidationFailedApplicationProblemPlusJSONResponse(
				validationProblem("body", fmt.Sprintf("1〜%d文字で書く", maxDraftNoteLength))),
		}, nil
	}

	rec, err := s.mealDrafts.AddMessage(ctx, req.DraftId, body)
	switch {
	case repository.IsNotFound(err):
		return openapi.AddMealDraftMessage404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	case repository.IsConflict(err):
		return openapi.AddMealDraftMessage409ApplicationProblemPlusJSONResponse{
			ConflictApplicationProblemPlusJSONResponse: openapi.ConflictApplicationProblemPlusJSONResponse(
				problem(409, "閉じた下書きには足せない", "記録済みか破棄済み")),
		}, nil
	case err != nil:
		return nil, err
	}
	s.launchAgent(ctx)

	return openapi.AddMealDraftMessage200JSONResponse(s.withDraftURLs(rec)), nil
}

// ConfirmMealDraft は items を下書きの日時で記録する。
func (s *Server) ConfirmMealDraft(ctx context.Context, req openapi.ConfirmMealDraftRequestObject) (openapi.ConfirmMealDraftResponseObject, error) {
	if s.mealDrafts == nil {
		return openapi.ConfirmMealDraft404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	}
	if req.Body == nil || len(req.Body.Items) == 0 {
		return confirmFailed("items", "記録する項目が無い"), nil
	}

	rec, err := s.mealDrafts.Get(ctx, req.DraftId)
	if repository.IsNotFound(err) {
		return openapi.ConfirmMealDraft404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	}
	if err != nil {
		return nil, err
	}

	// 手入力と同じ規則で区分と kcal を補う（時刻から区分、PFC から kcal）
	source := openapi.MealSourceAiEstimated
	items := make([]repository.MealInput, len(req.Body.Items))
	for i, it := range req.Body.Items {
		name := it.Name
		mi := openapi.MealInput{
			Date: rec.Draft.Date, At: rec.Draft.At, Name: &name, Qty: it.Qty,
			Kcal: it.Kcal, ProteinG: it.ProteinG, FatG: it.FatG, CarbG: it.CarbG, Source: &source,
		}
		if field, msg := validateMealInput(mi); msg != "" {
			return confirmFailed(fmt.Sprintf("items[%d].%s", i, field), msg), nil
		}
		items[i] = toMealInput(mi)
	}

	meals, err := s.mealDrafts.Confirm(ctx, req.DraftId, items)
	switch {
	case repository.IsNotFound(err):
		return openapi.ConfirmMealDraft404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: draftNotFound(),
		}, nil
	case repository.IsConflict(err):
		return openapi.ConfirmMealDraft409ApplicationProblemPlusJSONResponse{
			ConflictApplicationProblemPlusJSONResponse: openapi.ConflictApplicationProblemPlusJSONResponse(
				problem(409, "今は確定できない", "推定し直している最中か、既に閉じた下書き")),
		}, nil
	case err != nil:
		return nil, err
	}

	return openapi.ConfirmMealDraft200JSONResponse{Items: meals}, nil
}

// launchAgent はジョブを起動する。**失敗してもリクエストは失敗にしない。**
// 下書きは残っているので、次に起動したジョブが拾う。
func (s *Server) launchAgent(ctx context.Context) {
	if s.launcher == nil {
		return
	}
	if err := s.launcher.Launch(ctx); err != nil {
		slog.ErrorContext(ctx, "推定のジョブを起動できない", slog.Any("error", err))
	}
}

func (s *Server) withDraftURLs(rec repository.MealDraftRecord) openapi.MealDraft {
	d := rec.Draft
	if s.blobs == nil || !s.blobs.Enabled() {
		return d
	}
	now := time.Now()
	for i := range d.Photos {
		if i >= len(rec.PhotoKeys) {
			break
		}
		u, err := s.blobs.PresignGet(rec.PhotoKeys[i], viewURLExpiry, now)
		if err != nil {
			continue
		}
		d.Photos[i].Url = &u
	}

	return d
}

type draftPhoto struct {
	mimeType string
	body     []byte
}

type draftFormData struct {
	field   string
	photos  []draftPhoto
	note    string
	places  []string
	takenAt *time.Time
}

// readDraftForm は multipart から写真・一言・店の候補・時刻を取り出す。
// エラーのときは field にどの項目が悪いかを入れて返す。
func readDraftForm(r *multipart.Reader) (draftFormData, error) {
	var f draftFormData
	for {
		part, err := r.NextPart()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			f.field = "photos"

			return f, fmt.Errorf("フォームを読めない: %w", err)
		}

		if err := f.readPart(part); err != nil {
			return f, err
		}
		if err := part.Close(); err != nil {
			return f, fmt.Errorf("フォームを閉じられない: %w", err)
		}
	}

	switch {
	// **写真か一言のどちらかがあればよい。** 「吉野家のチゲ鍋定食食った」のように、
	// 写真なしで文章から推定できる（#402）
	case len(f.photos) == 0 && f.note == "":
		f.field = "photos"

		return f, errors.New("写真か一言のどちらかが要る")
	case len(f.photos) > maxDraftPhotos:
		f.field = "photos"

		return f, fmt.Errorf("写真は%d枚までにする", maxDraftPhotos)
	case len([]rune(f.note)) > maxDraftNoteLength:
		f.field = "note"

		return f, fmt.Errorf("一言は%d文字以下にする", maxDraftNoteLength)
	case len(f.places) > maxDraftPlaces:
		f.field = "places"

		return f, fmt.Errorf("店の候補は%d件までにする", maxDraftPlaces)
	}

	return f, nil
}

func (f *draftFormData) readPart(part *multipart.Part) error {
	switch part.FormName() {
	case "photos":
		body, err := io.ReadAll(io.LimitReader(part, maxDraftPhotoBytes+1))
		if err != nil {
			f.field = "photos"

			return fmt.Errorf("写真を読めない: %w", err)
		}
		if len(body) > maxDraftPhotoBytes {
			f.field = "photos"

			return fmt.Errorf("写真が大きすぎる（上限 %dMB）", maxDraftPhotoBytes>>20)
		}
		mimeType := photoMimeType(part.Header.Get("Content-Type"), body)
		if mimeType == "" {
			f.field = "photos"

			return errors.New("画像の形式が分からない（jpeg / png / webp / gif）")
		}
		f.photos = append(f.photos, draftPhoto{mimeType: mimeType, body: body})
	case "note":
		v, err := readField(part)
		if err != nil {
			f.field = "note"

			return err
		}
		f.note = strings.TrimSpace(v)
	case "places":
		v, err := readField(part)
		if err != nil {
			f.field = "places"

			return err
		}
		v = strings.TrimSpace(v)
		if v == "" {
			return nil
		}
		if len([]rune(v)) > maxDraftPlaceLen {
			f.field = "places"

			return fmt.Errorf("店名は%d文字以下にする", maxDraftPlaceLen)
		}
		f.places = append(f.places, v)
	case "takenAt":
		v, err := readField(part)
		if err != nil {
			f.field = "takenAt"

			return err
		}
		t, err := time.Parse(time.RFC3339, strings.TrimSpace(v))
		if err != nil {
			f.field = "takenAt"

			return errors.New("時刻は RFC 3339 で送る")
		}
		f.takenAt = &t
	}

	return nil
}

func readField(part *multipart.Part) (string, error) {
	// 1000 文字 × UTF-8 の最大4バイトに余裕を持たせる
	b, err := io.ReadAll(io.LimitReader(part, maxDraftNoteLength*4+1))
	if err != nil {
		return "", fmt.Errorf("項目を読めない: %w", err)
	}

	return string(b), nil
}

// photoMimeType は申告された形式を信じ、無ければ中身から判定する。
// iOS は application/octet-stream で送ってくることがある。
func photoMimeType(declared string, body []byte) string {
	if draftMimeTypes[declared] {
		return declared
	}
	if sniffed := http.DetectContentType(body); draftMimeTypes[sniffed] {
		return sniffed
	}

	return ""
}

func extensionOf(mimeType string) string {
	switch mimeType {
	case "image/png":
		return ".png"
	case "image/webp":
		return ".webp"
	case "image/gif":
		return ".gif"
	default:
		return ".jpg"
	}
}

func draftNotFound() openapi.NotFoundApplicationProblemPlusJSONResponse {
	return openapi.NotFoundApplicationProblemPlusJSONResponse(problem(404, "下書きが見つからない", ""))
}

func draftUnavailable() openapi.CreateMealDraft503ApplicationProblemPlusJSONResponse {
	return openapi.CreateMealDraft503ApplicationProblemPlusJSONResponse{
		ServiceUnavailableApplicationProblemPlusJSONResponse: openapi.ServiceUnavailableApplicationProblemPlusJSONResponse(
			problem(503, "写真の置き場が未設定", "R2 を設定すると使える。一言だけなら送れる。手で入力することもできる")),
	}
}

func draftFailed(field, message string) openapi.CreateMealDraft422ApplicationProblemPlusJSONResponse {
	return openapi.CreateMealDraft422ApplicationProblemPlusJSONResponse{
		ValidationFailedApplicationProblemPlusJSONResponse: openapi.ValidationFailedApplicationProblemPlusJSONResponse(
			validationProblem(field, message)),
	}
}

func confirmFailed(field, message string) openapi.ConfirmMealDraft422ApplicationProblemPlusJSONResponse {
	return openapi.ConfirmMealDraft422ApplicationProblemPlusJSONResponse{
		ValidationFailedApplicationProblemPlusJSONResponse: openapi.ValidationFailedApplicationProblemPlusJSONResponse(
			validationProblem(field, message)),
	}
}
