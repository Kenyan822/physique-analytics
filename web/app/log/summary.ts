/**
 * 重さの見出し。自重は「自重」「自重+10」「補助20」（#405。iOS と同じ）。
 * **補助を「-20」と出さない。** 負の重さは加重と見間違える
 */
export function weightLabel(weightKg: number, bodyweight = false): string {
  if (!bodyweight) return String(weightKg);
  if (weightKg < 0) return `補助${-weightKg}`;

  return weightKg === 0 ? "自重" : `自重+${weightKg}`;
}

/**
 * 1セットのトン数。**補助（自重で負の差分）は 0 にする**（#405）。
 * Web は体重を知らないので「体重 + 差分」が出せない。負を掛けるとトン数が減る
 */
export function setTonnage(s: { weightKg: number; reps: number; bodyweight?: boolean }): number {
  return Math.max(0, s.weightKg) * s.reps;
}

export type ExerciseSummary = {
  exerciseId: string;
  sets: number;
  tonnageKg: number;
};

/**
 * 今日の記録を種目ごとに畳む（セット数とトン数）。
 * 並びは最初に記録した種目から。ジムでは「今なにを何セットやったか」を
 * 一覧の下まで数えずに見たい。
 */
export function summarizeByExercise(
  sets: readonly { exerciseId: string; weightKg: number; reps: number }[],
): ExerciseSummary[] {
  const byId = new Map<string, ExerciseSummary>();
  for (const s of sets) {
    const cur = byId.get(s.exerciseId) ?? { exerciseId: s.exerciseId, sets: 0, tonnageKg: 0 };
    cur.sets += 1;
    cur.tonnageKg += s.weightKg * s.reps;
    byId.set(s.exerciseId, cur);
  }

  return [...byId.values()];
}
