import { expect, it } from "vitest";
import { totals } from "./planning";
import { optionsForHome } from "@/lib/booking/calendar";
it("keeps automatic slots scoped to each property in the same ZIP", () => {
  const calendar = {
    zones: ["75201"],
    windows: [
      { zip: "75201", minutes: 100, start: "2027-09-08T14:00:00Z", home: "a" },
    ],
  };
  expect(optionsForHome(calendar, "75201", 100, "a")).toHaveLength(1);
  expect(optionsForHome(calendar, "75201", 100, "b")).toEqual([]);
});
it("excludes cancellations and identifies incomplete labor estimates", () => {
  const j = {
    id: "a",
    status: "assigned",
    priceCents: 20000,
    estimatedCleanMinutes: 90,
  };
  expect(
    totals(
      [j, { ...j, id: "b", status: "scheduled" }, { ...j, status: "canceled" }],
      {
        a: {
          crew: [
            { id: "c", name: "Test", rate: 2000, employee: true, payout: 5000 },
          ],
          choices: [],
          revision: 1,
        },
      },
    ),
  ).toEqual({ booked: 40000, labor: 3000, unknown: 1, missing: 1 });
});
