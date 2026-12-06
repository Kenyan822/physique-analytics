package handler

import (
	"context"
	"unicode/utf8"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
)

// memoMaxChars は本文の上限。openapi.yaml の MemoInput.maxLength と DB の check と同じ。
// **文字数で数える。** バイト数だと日本語は 1/3 しか書けない
const memoMaxChars = 20000

// GetMemo は自由メモを返す（要件 G-01）。
func (s *Server) GetMemo(ctx context.Context, _ openapi.GetMemoRequestObject) (openapi.GetMemoResponseObject, error) {
	if s.memo == nil {
		return openapi.GetMemo200JSONResponse{Body: ""}, nil
	}
	m, err := s.memo.Get(ctx)
	if err != nil {
		return nil, err
	}

	return openapi.GetMemo200JSONResponse(m), nil
}

// PutMemo は自由メモを丸ごと置き換える（要件 G-01）。
func (s *Server) PutMemo(ctx context.Context, req openapi.PutMemoRequestObject) (openapi.PutMemoResponseObject, error) {
	if req.Body == nil {
		return memoFailed("body", "リクエストボディが無い"), nil
	}
	if s.memo == nil {
		return memoFailed("memo", "メモを保存できない設定になっている"), nil
	}
	if utf8.RuneCountInString(req.Body.Body) > memoMaxChars {
		return memoFailed("body", "メモが長すぎる（20000 文字まで）"), nil
	}

	m, err := s.memo.Put(ctx, req.Body.Body)
	if err != nil {
		return nil, err
	}

	return openapi.PutMemo200JSONResponse(m), nil
}

func memoFailed(field, message string) openapi.PutMemo422ApplicationProblemPlusJSONResponse {
	return openapi.PutMemo422ApplicationProblemPlusJSONResponse{
		ValidationFailedApplicationProblemPlusJSONResponse: openapi.ValidationFailedApplicationProblemPlusJSONResponse(
			validationProblem(field, message)),
	}
}
