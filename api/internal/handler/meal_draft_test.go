package handler_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/handler"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
)

type stubMealDrafts struct {
	mu         sync.Mutex
	created    *repository.MealDraftInput
	confirmed  []repository.MealInput
	message    string
	rec        repository.MealDraftRecord
	err        error
	confirmErr error
}

func (s *stubMealDrafts) Create(_ context.Context, in repository.MealDraftInput) (repository.MealDraftRecord, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.created = &in
	s.rec.Draft.Status = openapi.MealDraftStatusPending
	s.rec.Draft.Date = in.Date
	s.rec.Draft.At = in.At

	return s.rec, s.err
}

func (s *stubMealDrafts) Get(context.Context, uuid.UUID) (repository.MealDraftRecord, error) {
	return s.rec, s.err
}

func (s *stubMealDrafts) ListOpen(context.Context) ([]repository.MealDraftRecord, error) {
	return []repository.MealDraftRecord{s.rec}, s.err
}

func (s *stubMealDrafts) AddMessage(_ context.Context, _ uuid.UUID, body string) (repository.MealDraftRecord, error) {
	s.message = body

	return s.rec, s.err
}

func (s *stubMealDrafts) Discard(context.Context, uuid.UUID) error { return s.err }

func (s *stubMealDrafts) Confirm(_ context.Context, _ uuid.UUID, items []repository.MealInput) ([]openapi.Meal, error) {
	s.confirmed = items
	if s.confirmErr != nil {
		return nil, s.confirmErr
	}

	return []openapi.Meal{{Name: items[0].Name}}, nil
}

type stubUploader struct {
	mu   sync.Mutex
	keys []string
	err  error
}

func (s *stubUploader) Put(_ context.Context, key, _ string, _ []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.keys = append(s.keys, key)

	return s.err
}

type stubLauncher struct {
	calls int
	err   error
}

func (s *stubLauncher) Launch(context.Context) error {
	s.calls++

	return s.err
}

func draftServer(d *stubMealDrafts, b *stubBlobs, u *stubUploader, l *stubLauncher) http.Handler {
	srv := handler.New(stubPinger{}, &stubExercises{}, &stubWorkouts{},
		&stubTemplates{}, &stubSync{}, &stubTransfer{}, &stubBody{}, &stubMeals{},
		&stubPlan{}, &stubSeries{}, &stubMealSets{}, &stubContests{}, &stubBlood{},
		&stubEstimator{}, &stubPhotos{}, b)

	return handler.NewRouter(srv.WithMealDrafts(d, u, l))
}

type draftForm struct {
	photos  int
	note    string
	takenAt string
	places  []string
}

func (f draftForm) build(t *testing.T) (*bytes.Buffer, string) {
	t.Helper()

	var buf bytes.Buffer
	w := multipart.NewWriter(&buf)
	for range f.photos {
		h := map[string][]string{
			"Content-Disposition": {`form-data; name="photos"; filename="a.jpg"`},
			"Content-Type":        {"image/jpeg"},
		}
		part, err := w.CreatePart(h)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := part.Write([]byte{0xFF, 0xD8, 0xFF, 0xE0}); err != nil {
			t.Fatal(err)
		}
	}
	fields := map[string][]string{"note": {f.note}, "takenAt": {f.takenAt}, "places": f.places}
	for name, values := range fields {
		for _, v := range values {
			if v == "" {
				continue
			}
			if err := w.WriteField(name, v); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	return &buf, w.FormDataContentType()
}

func send(t *testing.T, srv http.Handler, method, path, contentType string, body *bytes.Buffer) *httptest.ResponseRecorder {
	t.Helper()

	if body == nil {
		body = &bytes.Buffer{}
	}
	req := httptest.NewRequestWithContext(t.Context(), method, path, body)
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, req)

	return rec
}

func TestCreateMealDraft_写真を保存して推定を始める(t *testing.T) {
	t.Parallel()

	d, u, l := &stubMealDrafts{}, &stubUploader{}, &stubLauncher{}
	body, ct := draftForm{
		photos: 2, note: " 大盛り ", takenAt: "2028-06-15T03:30:00Z", places: []string{"牛丼屋A", "カフェB"},
	}.build(t)

	rec := send(t, draftServer(d, &stubBlobs{enabled: true}, u, l), http.MethodPost, "/v1/meal-drafts", ct, body)

	if rec.Code != http.StatusCreated {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	if len(u.keys) != 2 || !strings.HasPrefix(u.keys[0], "meals/2028-06-15/") || u.keys[0] == u.keys[1] {
		t.Errorf("保存したキー = %v, want meals/<日付>/ の下に別々に 2 枚", u.keys)
	}
	in := d.created
	if in == nil {
		t.Fatal("下書きが作られていない")
	}
	// EXIF の時刻（UTC）を JST の日付と時刻にする（ADR-0013）
	if in.Date.Format("2006-01-02") != "2028-06-15" || in.At == nil || *in.At != "12:30" {
		t.Errorf("日時 = %v %v, want 2028-06-15 12:30", in.Date, in.At)
	}
	if in.Note != "大盛り" {
		t.Errorf("Note = %q, want 前後の空白を落とした一言", in.Note)
	}
	if len(in.Places) != 2 || in.Places[0] != "牛丼屋A" {
		t.Errorf("Places = %v, want 送った順", in.Places)
	}
	if len(in.Photos) != 2 || in.Photos[0].Key != u.keys[0] || in.Photos[0].MimeType != "image/jpeg" {
		t.Errorf("Photos = %+v", in.Photos)
	}
	if l.calls != 1 {
		t.Errorf("推定の起動 = %d 回, want 1", l.calls)
	}
}

func TestCreateMealDraft_推定の起動に失敗しても下書きは返す(t *testing.T) {
	t.Parallel()

	// 下書きは残っているので、次に起動したジョブが拾う
	body, ct := draftForm{photos: 1}.build(t)
	rec := send(t, draftServer(&stubMealDrafts{}, &stubBlobs{enabled: true}, &stubUploader{},
		&stubLauncher{err: errors.New("起動できない")}), http.MethodPost, "/v1/meal-drafts", ct, body)

	if rec.Code != http.StatusCreated {
		t.Errorf("status = %d, want 201", rec.Code)
	}
}

func TestCreateMealDraft_一言だけでも作れる(t *testing.T) {
	t.Parallel()

	// 「吉野家のチゲ鍋定食食った」のように、写真なしで文章から推定する（#402）
	d, u, l := &stubMealDrafts{}, &stubUploader{}, &stubLauncher{}
	body, ct := draftForm{note: "吉野家のチゲ鍋定食食った"}.build(t)
	rec := send(t, draftServer(d, &stubBlobs{enabled: true}, u, l), http.MethodPost, "/v1/meal-drafts", ct, body)

	if rec.Code != http.StatusCreated {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	if d.created == nil || len(d.created.Photos) != 0 || d.created.Note != "吉野家のチゲ鍋定食食った" {
		t.Errorf("created = %+v", d.created)
	}
	if len(u.keys) != 0 || l.calls != 1 {
		t.Errorf("保存した写真 = %v, 起動 = %d 回", u.keys, l.calls)
	}
}

func TestCreateMealDraft_写真も一言も無ければ422(t *testing.T) {
	t.Parallel()

	body, ct := draftForm{takenAt: "2028-06-15T03:30:00Z"}.build(t)
	rec := send(t, draftServer(&stubMealDrafts{}, &stubBlobs{enabled: true}, &stubUploader{}, &stubLauncher{}),
		http.MethodPost, "/v1/meal-drafts", ct, body)

	if rec.Code != http.StatusUnprocessableEntity {
		t.Errorf("status = %d, want 422", rec.Code)
	}
}

func TestCreateMealDraft_一言だけなら写真の置き場が無くても作れる(t *testing.T) {
	t.Parallel()

	// 写真を置かないので R2 は要らない
	body, ct := draftForm{note: "吉野家の牛丼並"}.build(t)
	rec := send(t, draftServer(&stubMealDrafts{}, &stubBlobs{enabled: false}, &stubUploader{}, &stubLauncher{}),
		http.MethodPost, "/v1/meal-drafts", ct, body)

	if rec.Code != http.StatusCreated {
		t.Errorf("status = %d, want 201", rec.Code)
	}
}

func TestCreateMealDraft_写真の置き場が未設定なら503(t *testing.T) {
	t.Parallel()

	body, ct := draftForm{photos: 1}.build(t)
	rec := send(t, draftServer(&stubMealDrafts{}, &stubBlobs{enabled: false}, &stubUploader{}, &stubLauncher{}),
		http.MethodPost, "/v1/meal-drafts", ct, body)

	if rec.Code != http.StatusServiceUnavailable {
		t.Errorf("status = %d, want 503", rec.Code)
	}
}

func TestGetMealDraft_写真に署名付きURLを付ける(t *testing.T) {
	t.Parallel()

	d := &stubMealDrafts{}
	d.rec.Draft.Photos = make([]openapi.MealDraftPhoto, 1)
	d.rec.PhotoKeys = []string{"meals/2028-06-15/a.jpg"}

	rec := send(t, draftServer(d, &stubBlobs{enabled: true}, &stubUploader{}, &stubLauncher{}),
		http.MethodGet, "/v1/meal-drafts/"+uuid.NewString(), "", nil)

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	var got openapi.MealDraft
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.Photos[0].Url == nil || !strings.Contains(*got.Photos[0].Url, "meals/2028-06-15/a.jpg") {
		t.Errorf("Url = %v", got.Photos[0].Url)
	}
}

func TestAddMealDraftMessage_推定をやり直す(t *testing.T) {
	t.Parallel()

	d, l := &stubMealDrafts{}, &stubLauncher{}
	rec := send(t, draftServer(d, &stubBlobs{enabled: true}, &stubUploader{}, l),
		http.MethodPost, "/v1/meal-drafts/"+uuid.NewString()+"/messages", "application/json",
		bytes.NewBufferString(`{"body":"並じゃなくて大盛り"}`))

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	if d.message != "並じゃなくて大盛り" || l.calls != 1 {
		t.Errorf("message = %q, 起動 = %d 回", d.message, l.calls)
	}
}

func TestAddMealDraftMessage_閉じた下書きなら409(t *testing.T) {
	t.Parallel()

	d := &stubMealDrafts{err: repository.ErrConflict}
	rec := send(t, draftServer(d, &stubBlobs{enabled: true}, &stubUploader{}, &stubLauncher{}),
		http.MethodPost, "/v1/meal-drafts/"+uuid.NewString()+"/messages", "application/json",
		bytes.NewBufferString(`{"body":"大盛り"}`))

	if rec.Code != http.StatusConflict {
		t.Errorf("status = %d, want 409", rec.Code)
	}
}

func TestConfirmMealDraft_区分とkcalを補って記録する(t *testing.T) {
	t.Parallel()

	at := "12:30"
	d := &stubMealDrafts{}
	d.rec.Draft.Date = openapi_types.Date{Time: time.Date(2028, 6, 15, 0, 0, 0, 0, time.UTC)}
	d.rec.Draft.At = &at

	rec := send(t, draftServer(d, &stubBlobs{enabled: true}, &stubUploader{}, &stubLauncher{}),
		http.MethodPost, "/v1/meal-drafts/"+uuid.NewString()+"/confirm", "application/json",
		bytes.NewBufferString(`{"items":[{"name":"鶏むね","proteinG":46,"fatG":3,"carbG":0}]}`))

	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body)
	}
	if len(d.confirmed) != 1 {
		t.Fatalf("記録 = %d 件", len(d.confirmed))
	}
	got := d.confirmed[0]
	if got.Slot == nil || *got.Slot != openapi.Lunch {
		t.Errorf("Slot = %v, want 下書きの時刻から昼食", got.Slot)
	}
	if got.Kcal == nil || *got.Kcal != 211 {
		t.Errorf("Kcal = %v, want PFC から 211", got.Kcal)
	}
}

func TestConfirmMealDraft_推定中なら409(t *testing.T) {
	t.Parallel()

	d := &stubMealDrafts{confirmErr: repository.ErrConflict}
	rec := send(t, draftServer(d, &stubBlobs{enabled: true}, &stubUploader{}, &stubLauncher{}),
		http.MethodPost, "/v1/meal-drafts/"+uuid.NewString()+"/confirm", "application/json",
		bytes.NewBufferString(`{"items":[{"name":"牛めし","kcal":670}]}`))

	if rec.Code != http.StatusConflict {
		t.Errorf("status = %d, want 409", rec.Code)
	}
}
