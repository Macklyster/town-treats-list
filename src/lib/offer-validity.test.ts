import { describe, expect, it, vi } from "vitest";
import { formatDateOnly } from "./format";
import { mapRow } from "./offers-api";

vi.mock("@/integrations/supabase/client", () => ({ supabase: {} }));

describe("offer calendar validity", () => {
  it.each([
    ["2026-12-30", "30/12/2026"],
    ["2027-01-05", "05/01/2027"],
    ["2027-01-01", "01/01/2027"],
    ["2028-02-29", "29/02/2028"],
  ])("preserves the registered date %s in panels and published offers", (date, expected) => {
    expect(formatDateOnly(date)).toBe(expected);
    expect(mapRow({ valid_until: date }).validUntil).toBe(expected);
  });

  it("keeps undated offers without an invented validity", () => {
    expect(formatDateOnly(null)).toBe("");
    expect(formatDateOnly(undefined)).toBe("");
    expect(mapRow({ valid_until: null }).validUntil).toBe("");
  });
});