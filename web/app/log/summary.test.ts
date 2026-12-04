import { describe, expect, it } from "vitest";

import { setTonnage, summarizeByExercise, weightLabel } from "./summary";

// 自重の種目の加重・補助（#405）。iOS と同じ見出しにする
describe("weightLabel", () => {
  it.each([
    [80, false, "80"],
    [0, true, "自重"],
    [10, true, "自重+10"],
    [-20, true, "補助20"],
    [-2.5, true, "補助2.5"],
  ])("%d（自重 %s）→ %s", (kg, bodyweight, want) => {
    expect(weightLabel(kg, bodyweight)).toBe(want);
  });
});

// **補助（負の加重）でトン数を減らさない。** Web は体重を知らないので、
// 自重の差分が負なら 0 とみなす
describe("setTonnage", () => {
  it("通常は重さ × 回数", () => {
    expect(setTonnage({ weightKg: 80, reps: 5 })).toBe(400);
  });
  it("補助は引き算にしない", () => {
    expect(setTonnage({ weightKg: -20, bodyweight: true, reps: 8 })).toBe(0);
  });
});

describe("summarizeByExercise", () => {
  it("種目ごとにセット数とトン数を畳む", () => {
    const got = summarizeByExercise([
      { exerciseId: "bench", weightKg: 60, reps: 8 },
      { exerciseId: "bench", weightKg: 62.5, reps: 6 },
      { exerciseId: "squat", weightKg: 80, reps: 5 },
    ]);
    expect(got).toEqual([
      { exerciseId: "bench", sets: 2, tonnageKg: 60 * 8 + 62.5 * 6 },
      { exerciseId: "squat", sets: 1, tonnageKg: 400 },
    ]);
  });

  it("並びは最初に記録した種目から（途中で戻っても順は変わらない）", () => {
    const got = summarizeByExercise([
      { exerciseId: "squat", weightKg: 80, reps: 5 },
      { exerciseId: "bench", weightKg: 60, reps: 8 },
      { exerciseId: "squat", weightKg: 85, reps: 3 },
    ]);
    expect(got.map((g) => g.exerciseId)).toEqual(["squat", "bench"]);
    expect(got[0].sets).toBe(2);
  });

  it("記録が無ければ空", () => {
    expect(summarizeByExercise([])).toEqual([]);
  });
});
