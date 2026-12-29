import { describe, expect, it } from "vitest";
import {
  QuotedPriceError,
  isPositiveQuotedPriceCents,
  requirePositiveQuotedPriceCents,
} from "./quoted-price";

describe("requirePositiveQuotedPriceCents", () => {
  it("accepts a positive whole number of cents", () => {
    expect(requirePositiveQuotedPriceCents(17000)).toBe(17000);
    expect(isPositiveQuotedPriceCents(1)).toBe(true);
  });

  it.each([null, undefined, 0, -1, 1.5, Number.NaN, "17000"])(
    "refuses %j",
    (value) => {
      expect(isPositiveQuotedPriceCents(value)).toBe(false);
      expect(() => requirePositiveQuotedPriceCents(value)).toThrow(QuotedPriceError);
    },
  );
});
