/**
 * A booking, lead, or job may only be stored with a quoted price above zero.
 *
 * `buildQuote()` already throws rather than returning $0 for an unsellable
 * combination. This is the write-side backstop: null, undefined, a non-integer,
 * or a total that is not strictly positive is refused before anything is saved.
 */

export class QuotedPriceError extends Error {
  constructor(message = "a quoted price greater than zero is required") {
    super(message);
    this.name = "QuotedPriceError";
  }
}

export function isPositiveQuotedPriceCents(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

export function requirePositiveQuotedPriceCents(value: unknown): number {
  if (!isPositiveQuotedPriceCents(value)) {
    throw new QuotedPriceError();
  }
  return value;
}
