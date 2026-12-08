package handler

import (
	"context"
	"errors"
	"math"
	"time"

	openapi_types "github.com/oapi-codegen/runtime/types"

	"github.com/Kenyan822/physique-analytics/api/gen/openapi"
)

// PutTargetCarryover は前日の超過分をその日の目標から引く（要件 N-10）。
//
// **押した時点の値で保存する。** 前日の記録を後から直しても、引いた量は変わらない。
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

// DeleteTargetCarryover は引いた超過分を取り消す。引いていなくても 200。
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
// **前日に表示していた目標で比べる**（前日にも超過分を引いていれば、引いたあとの目標）。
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

// subtractFloor は目標から超過分を引く。**0 を下回らない**（負の目標は意味を持たない）
func subtractFloor(t, c openapi.Macros) openapi.Macros {
	return openapi.Macros{
		Kcal:     max(t.Kcal-c.Kcal, 0),
		ProteinG: max(t.ProteinG-c.ProteinG, 0),
		FatG:     max(t.FatG-c.FatG, 0),
		CarbG:    max(t.CarbG-c.CarbG, 0),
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
