import { describe, expect, it } from "vitest";

import { EMPTY_DRAFT } from "./draft";

describe("EMPTY_DRAFT", () => {
  it("手入力として始まる", () => {
    expect(EMPTY_DRAFT.source).toBe("manual");
  });
});
