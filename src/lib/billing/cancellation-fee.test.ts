import { describe, expect, it } from "vitest";
import {
  CancellationFeeError,
  DAY_OF_CANCELLATION_FEE_SHARE,
  dayOfCancellationFeeCents,
} from "./cancellation-fee";

describe("day-of cancellation fee", () => {
  it("is half the job price", () => {
    expect(DAY_OF_CANCELLATION_FEE_SHARE).toBe(0.5);
    expect(dayOfCancellationFeeCents(17000)).toBe(8500);
    expect(dayOfCancellationFeeCents(20000)).toBe(10000);
  });

  it("rounds half away from zero to the nearest cent", () => {
    // 50% of 101¢ is 50.5¢, which rounds to 51¢ rather than shaving the fee.
    expect(dayOfCancellationFeeCents(101)).toBe(51);
    expect(dayOfCancellationFeeCents(1)).toBe(1);
    expect(dayOfCancellationFeeCents(0)).toBe(0);
  });

  it("refuses a price that is not a non-negative whole number of cents", () => {
    expect(() => dayOfCancellationFeeCents(-1)).toThrow(CancellationFeeError);
    expect(() => dayOfCancellationFeeCents(10.5)).toThrow(CancellationFeeError);
    expect(() => dayOfCancellationFeeCents(Number.NaN)).toThrow(CancellationFeeError);
  });
});
