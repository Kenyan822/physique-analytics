package handler

import (
	"context"
	"errors"
	"math"
	"time"

	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
)

// PutTargetCarryover は前日の超過分をその日の記録に足す（要件 N-10）。
//
// **食事の記録としては保存しない。** 実際に食べた量ではないので、記録に混ぜると
// 摂取量から TDEE を推定する計算（週次レポート）が二重に数える。
//
// **押した時点の値で保存する。** 前日の記録を後から直しても、足した量は変わらない。
// 直したら押し直せばよい（上書きする）。
func (s *Server) PutTargetCarryover(ctx context.Context, req openapi.PutTargetCarryoverRequestObject) (openapi.PutTargetCarryoverResponseObject, error) {
	if s.carryovers == nil {
		return carryoverFailed("carryover", "前日の超過分を保存する場所が無い"), nil
	}

	excess, err := s.excessOfDayBefore(ctx, req.Date)
	if err != nil {
		return nil, err
	}
	if excess == nil {
		return carryoverFailed("carryover", "前日に目標を超えた分が無い（または前日の目標が無い）"), nil
	}
	if err := s.carryovers.Put(ctx, req.Date.Time, *excess); err != nil {
		return nil, err
	}

	out, err := s.dailyTargets(ctx, req.Date, true)
	if err != nil {
		return nil, err
	}

	return openapi.PutTargetCarryover200JSONResponse(out), nil
}

// DeleteTargetCarryover は足した超過分を取り消す。足していなくても 200。
func (s *Server) DeleteTargetCarryover(ctx context.Context, req openapi.DeleteTargetCarryoverRequestObject) (openapi.DeleteTargetCarryoverResponseObject, error) {
	if s.carryovers != nil {
		if err := s.carryovers.Delete(ctx, req.Date.Time); err != nil {
			return nil, err
		}
	}

	out, err := s.dailyTargets(ctx, req.Date, true)
	var noTarget *noTargetError
	if errors.As(err, &noTarget) {
		return openapi.DeleteTargetCarryover422ApplicationProblemPlusJSONResponse{
			ValidationFailedApplicationProblemPlusJSONResponse: openapi.ValidationFailedApplicationProblemPlusJSONResponse(
				validationProblem("phases", noTarget.Error())),
		}, nil
	}
	if err != nil {
		return nil, err
	}

	return openapi.DeleteTargetCarryover200JSONResponse(out), nil
}

// excessOfDayBefore は date の前日に目標を超えた分を返す。
//
// **前日に表示していた合計で比べる**（前日にも超過分を足していれば、足したあとの合計）。
// 足りなかった栄養素は 0（不足は持ち越さない。PM の決定 2026-12-08）。
// 前日に目標が無い、またはどれも超えていなければ nil。
func (s *Server) excessOfDayBefore(ctx context.Context, date openapi_types.Date) (*openapi.Macros, error) {
	prev := openapi_types.Date{Time: date.AddDate(0, 0, -1)}
	day, err := s.dailyTargets(ctx, prev, false)
	var noTarget *noTargetError
	if errors.As(err, &noTarget) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if day.Target == nil {
		return nil, nil
	}

	t, c := *day.Target, day.Consumed
	excess := openapi.Macros{
		// kcal は整数にそろえる。iOS は目標の kcal を整数で受ける
		Kcal:     float32(math.Round(float64(over(c.Kcal, t.Kcal)))),
		ProteinG: round1(over(c.ProteinG, t.ProteinG)),
		FatG:     round1(over(c.FatG, t.FatG)),
		CarbG:    round1(over(c.CarbG, t.CarbG)),
	}
	if excess == (openapi.Macros{}) {
		return nil, nil
	}

	return &excess, nil
}

func (s *Server) loadCarryover(ctx context.Context, date time.Time) (*openapi.Macros, error) {
	if s.carryovers == nil {
		return nil, nil
	}

	return s.carryovers.On(ctx, date)
}

func addMacros(a, b openapi.Macros) openapi.Macros {
	return openapi.Macros{
		Kcal:     a.Kcal + b.Kcal,
		ProteinG: a.ProteinG + b.ProteinG,
		FatG:     a.FatG + b.FatG,
		CarbG:    a.CarbG + b.CarbG,
	}
}

func over(consumed, target float32) float32 {
	return max(consumed-target, 0)
}

func round1(v float32) float32 {
	return float32(math.Round(float64(v)*10) / 10)
}

func carryoverFailed(field, message string) openapi.PutTargetCarryover422ApplicationProblemPlusJSONResponse {
	return openapi.PutTargetCarryover422ApplicationProblemPlusJSONResponse{
		ValidationFailedApplicationProblemPlusJSONResponse: openapi.ValidationFailedApplicationProblemPlusJSONResponse(
			validationProblem(field, message)),
	}
}
