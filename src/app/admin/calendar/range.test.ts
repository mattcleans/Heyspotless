import { expect, it } from "vitest";
import { toCalendarDate } from "@/lib/time/zone";
import { period } from "./range";
it("includes every day and complete Sunday to Saturday rows", () => {
  const m = period(toCalendarDate("2024-02-29")!, "month");
  expect(m.days[0]).toBe("2024-01-28");
  expect(m.days.at(-1)).toBe("2024-03-02");
  expect(m.days).toHaveLength(35);
  expect(m.next).toBe("2024-03-01");
});
it("crosses December without skipping a week", () => {
  const w = period(toCalendarDate("2026-12-31")!, "week");
  expect(w.days).toHaveLength(7);
  expect(w.next).toBe("2027-01-07");
  expect(w.days[6]).toBe("2027-01-02");
});
it("queries Dallas midnight to midnight across daylight saving", () => {
  const { from, until } = period(
    toCalendarDate("2026-03-08")!,
    "day",
  ).scheduledRange;
  expect(from.toISOString()).toBe("2026-03-08T06:00:00.000Z");
  expect(until.toISOString()).toBe("2026-03-09T05:00:00.000Z");
});
