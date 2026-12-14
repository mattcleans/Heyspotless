import { describe, it, expect } from "vitest";
import { optionsForHome, windowInput } from "./calendar";

describe("online availability", () => {
  const calendar = {
    zones: ["75201", "75202"],
    windows: [{ zip: "75201", minutes: 180, start: "2027-07-09T14:00:00Z" }],
  };
  it("distinguishes manual requests from a sold-out area", () => {
    expect(optionsForHome(calendar, "75203", 90)).toBeNull();
    expect(optionsForHome(calendar, "75202", 90)).toEqual([]);
  });
  it("filters by duration and formats Dallas time for ZIP+4", () => {
    expect(optionsForHome(calendar, "75201-1234", 180)).toEqual([
      "2027-07-09T09:00",
    ]);
    expect(optionsForHome(calendar, "75201", 181)).toEqual([]);
  });
  it("rejects missing and repeated Dallas hours and invalid capacity", () => {
    const f = new FormData();
    f.set("zip", "75201");
    f.set("minutes", "240");
    f.set("open", "1");
    for (const time of ["2027-03-14T02:30", "2027-11-07T01:30"]) {
      f.set("start", time);
      expect(windowInput(f)).toBeNull();
    }
    f.set("start", "2027-01-03T09:00");
    expect(windowInput(f)?.p_start).toBe("2027-01-03T15:00:00.000Z");
    f.set("open", "-1");
    expect(windowInput(f)).toBeNull();
    f.set("open", "0");
    expect(windowInput(f)?.p_open).toBe(0);
  });
});
