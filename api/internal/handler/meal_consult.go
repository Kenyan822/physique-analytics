package handler

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"
	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
	"github.com/Kenyan822/physique-analytics/api/internal/repository"
)

// 本文と店の上限は openapi.yaml と揃える
const (
	maxConsultBodyRunes = 1000
	maxConsultPlaces    = 10
	maxPlaceRunes       = 100
	consultListLimit    = 20
)

// MealConsultRepository は残りの PFC からの相談へのアクセス（要件 N-09）。
type MealConsultRepository interface {
	Create(ctx context.Context, in repository.MealConsultInput) (openapi.MealConsult, error)
	Get(ctx context.Context, id uuid.UUID) (openapi.MealConsult, error)
	List(ctx context.Context, limit int) ([]openapi.MealConsult, error)
	AddMessage(ctx context.Context, id uuid.UUID, body string, msgContext json.RawMessage) (openapi.MealConsult, error)
}

// WithMealConsults は相談の置き場所を差す。返事を書くのは食事の下書きと同じジョブで
// （ADR-0019）、起動には WithMealDrafts で差した launcher を使う
func (s *Server) WithMealConsults(r MealConsultRepository) *Server {
	s.mealConsults = r

	return s
}

// ListMealConsults は新しい相談から返す。
func (s *Server) ListMealConsults(ctx context.Context, _ openapi.ListMealConsultsRequestObject) (openapi.ListMealConsultsResponseObject, error) {
	if s.mealConsults == nil {
		return openapi.ListMealConsults200JSONResponse{Items: []openapi.MealConsult{}}, nil
	}

	items, err := s.mealConsults.List(ctx, consultListLimit)
	if err != nil {
		return nil, err
	}

	return openapi.ListMealConsults200JSONResponse{Items: items}, nil
}

// CreateMealConsult は相談を始める。返事はジョブが 1〜2 分後に書く。
func (s *Server) CreateMealConsult(ctx context.Context, req openapi.CreateMealConsultRequestObject) (openapi.CreateMealConsultResponseObject, error) {
	if s.mealConsults == nil {
		return consultCreateFailed("body", "相談の置き場所が未設定"), nil
	}
	if req.Body == nil {
		return consultCreateFailed("body", "リクエストボディが無い"), nil
	}
	// 生成コードは必須項目を確かめない。省くとゼロ値（0001-01-01）で届く
	if req.Body.Date.IsZero() {
		return consultCreateFailed("date", "日付が無い"), nil
	}

	body, msg := consultBody(req.Body.Body)
	if msg != "" {
		return consultCreateFailed("body", msg), nil
	}
	var places []string
	if req.Body.Places != nil {
		places = *req.Body.Places
	}
	if len(places) > maxConsultPlaces {
		return consultCreateFailed("places", fmt.Sprintf("店は %d 件まで", maxConsultPlaces)), nil
	}
	for _, p := range places {
		if n := utf8.RuneCountInString(p); n == 0 || n > maxPlaceRunes {
			return consultCreateFailed("places", fmt.Sprintf("店名は 1〜%d 文字", maxPlaceRunes)), nil
		}
	}

	msgCtx, err := s.consultContext(ctx, req.Body.Date)
	if err != nil {
		return nil, err
	}

	c, err := s.mealConsults.Create(ctx, repository.MealConsultInput{
		Date: req.Body.Date, Body: body, Places: places, Context: msgCtx,
	})
	if err != nil {
		return nil, err
	}
	s.launchAgent(ctx)

	return openapi.CreateMealConsult202JSONResponse(c), nil
}

// GetMealConsult は相談をメッセージ付きで返す。端末は返事が来るまでこれを引き直す。
func (s *Server) GetMealConsult(ctx context.Context, req openapi.GetMealConsultRequestObject) (openapi.GetMealConsultResponseObject, error) {
	if s.mealConsults == nil {
		return openapi.GetMealConsult404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: consultNotFound(),
		}, nil
	}

	c, err := s.mealConsults.Get(ctx, req.ConsultId)
	if repository.IsNotFound(err) {
		return openapi.GetMealConsult404ApplicationProblemPlusJSONResponse{
			NotFoundApplicationProblemPlusJSONResponse: consultNotFound(),
		}, nil
	}
	if err != nil {
		return nil, err
	}

	return openapi.GetMealConsult200JSONResponse(c), nil
}

// AddMealConsultMessage は相談を続ける。**残りはその時点のものを添え直す** ——
// 相談の間に食べたものを記録していれば、残りは変わっている。
func (s *Server) AddMealConsultMessage(ctx context.Context, req openapi.AddMealConsultMessageRequestObject) (openapi.AddMealConsultMessageResponseObject, error) {
	notFound := openapi.AddMealConsultMessage404ApplicationProblemPlusJSONResponse{
		NotFoundApplicationProblemPlusJSONResponse: consultNotFound(),
	}
	if s.mealConsults == nil {
		return notFound, nil
	}
	if req.Body == nil {
		return consultMessageFailed("リクエストボディが無い"), nil
	}
	body, msg := consultBody(req.Body.Body)
	if msg != "" {
		return consultMessageFailed(msg), nil
	}

	c, err := s.mealConsults.Get(ctx, req.ConsultId)
	if repository.IsNotFound(err) {
		return notFound, nil
	}
	if err != nil {
		return nil, err
	}

	msgCtx, err := s.consultContext(ctx, c.Date)
	if err != nil {
		return nil, err
	}

	c, err = s.mealConsults.AddMessage(ctx, req.ConsultId, body, msgCtx)
	if repository.IsNotFound(err) {
		return notFound, nil
	}
	if err != nil {
		return nil, err
	}
	s.launchAgent(ctx)

	return openapi.AddMealConsultMessage202JSONResponse(c), nil
}

// consultFood は食品マスタのうちエージェントに渡す項目。
// **自分のプロテインなどで埋められるかを考えさせるため**に渡す
type consultFood struct {
	Name     string   `json:"name"`
	Qty      *string  `json:"qty,omitempty"`
	ProteinG *float32 `json:"proteinG,omitempty"`
	FatG     *float32 `json:"fatG,omitempty"`
	CarbG    *float32 `json:"carbG,omitempty"`
}

// consultContextBody は送った時点の前提。メッセージに保存し、エージェントに渡す
type consultContextBody struct {
	Remaining *openapi.Macros `json:"remaining,omitempty"`
	Target    *openapi.Macros `json:"target,omitempty"`
	Consumed  *openapi.Macros `json:"consumed,omitempty"`
	FoodItems []consultFood   `json:"foodItems"`
}

// consultContext はその日の残りと食品マスタを集める。
// 目標が決まっていない（フェーズも手動目標も無い）日は残りを入れない。相談自体は受ける
func (s *Server) consultContext(ctx context.Context, date openapi_types.Date) (json.RawMessage, error) {
	out := consultContextBody{FoodItems: []consultFood{}}

	res, err := s.GetDailyTargets(ctx, openapi.GetDailyTargetsRequestObject{Date: date})
	if err != nil {
		return nil, err
	}
	if t, ok := res.(openapi.GetDailyTargets200JSONResponse); ok {
		consumed := t.Consumed
		out.Remaining, out.Target, out.Consumed = t.Remaining, t.Target, &consumed
	}

	if s.foodItems != nil {
		items, err := s.foodItems.List(ctx, "")
		if err != nil {
			return nil, err
		}
		for _, f := range items {
			out.FoodItems = append(out.FoodItems, consultFood{
				Name: f.Name, Qty: f.Qty, ProteinG: f.ProteinG, FatG: f.FatG, CarbG: f.CarbG,
			})
		}
	}

	b, err := json.Marshal(out)
	if err != nil {
		return nil, fmt.Errorf("相談の前提を書けない: %w", err)
	}

	return b, nil
}

// consultBody は前後の空白を落とし、長さを確かめる。問題があれば理由を返す
func consultBody(raw string) (string, string) {
	body := strings.TrimSpace(raw)
	switch {
	case body == "":
		return "", "本文が空"
	case utf8.RuneCountInString(body) > maxConsultBodyRunes:
		return "", fmt.Sprintf("本文は %d 文字まで", maxConsultBodyRunes)
	}

	return body, ""
}

func consultNotFound() openapi.NotFoundApplicationProblemPlusJSONResponse {
	return openapi.NotFoundApplicationProblemPlusJSONResponse(problem(404, "相談が見つからない", ""))
}

func consultCreateFailed(field, message string) openapi.CreateMealConsult422ApplicationProblemPlusJSONResponse {
	return openapi.CreateMealConsult422ApplicationProblemPlusJSONResponse{
		ValidationFailedApplicationProblemPlusJSONResponse: openapi.ValidationFailedApplicationProblemPlusJSONResponse(
			validationProblem(field, message)),
	}
}

func consultMessageFailed(message string) openapi.AddMealConsultMessage422ApplicationProblemPlusJSONResponse {
	return openapi.AddMealConsultMessage422ApplicationProblemPlusJSONResponse{
		ValidationFailedApplicationProblemPlusJSONResponse: openapi.ValidationFailedApplicationProblemPlusJSONResponse(
			validationProblem("body", message)),
	}
}
