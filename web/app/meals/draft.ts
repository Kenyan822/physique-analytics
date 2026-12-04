import type { MealSource } from "@/lib/api/client";

/**
 * 入力中の1件。**数値は文字列のまま持つ**（小数を打てるようにするため）。
 *
 * `source` を持たせているのは、**どこから来た値かを記録に残す**ため。
 * 推定値の比率が高い週は体重トレンドとの整合が取れない可能性があり、
 * 分析の確度を下げて扱う（docs/03-architecture/02-data-model.md）。
 */
export type Draft = {
  name: string;
  qty: string;
  kcal: string;
  proteinG: string;
  fatG: string;
  carbG: string;
  source: MealSource;
};

export const EMPTY_DRAFT: Draft = {
  name: "",
  qty: "",
  kcal: "",
  proteinG: "",
  fatG: "",
  carbG: "",
  source: "manual",
};
