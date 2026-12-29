/**
 * Day-of cancellation fee policy.
 *
 * POLICY: a same-day cancellation is half the job price. This module only
 * states that share and computes the fee in cents. It does not charge a card,
 * write an invoice, or send a message.
 *
 * Rounding: half away from zero, to the nearest cent, via `Math.round` on a
 * non-negative amount. An odd number of cents therefore rounds the extra half
 * cent onto the fee (101¢ → 51¢).
 */

export const DAY_OF_CANCELLATION_FEE_SHARE = 0.5;

export class CancellationFeeError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "CancellationFeeError";
  }
}

export function dayOfCancellationFeeCents(jobPriceCents: number): number {
  if (!Number.isSafeInteger(jobPriceCents) || jobPriceCents < 0) {
    throw new CancellationFeeError(
      `job price must be a non-negative whole number of cents, got ${jobPriceCents}`,
    );
  }
  return Math.round(jobPriceCents * DAY_OF_CANCELLATION_FEE_SHARE);
}
