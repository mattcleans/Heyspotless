import {
  addCalendarDays,
  addMonths,
  calendarDaysBetween,
  dayOfWeek,
  startOfCalendarDay,
  yearMonthOf,
  type CalendarDate,
} from "@/lib/time/zone";

export type View = "day" | "week" | "month";
function monthStart(day: CalendarDate, offset: number) {
  const { year, month } = addMonths(yearMonthOf(day), offset);
  return `${year}-${String(month).padStart(2, "0")}-01` as CalendarDate;
}
export function period(day: CalendarDate, view: View) {
  const first = view === "month" ? monthStart(day, 0) : day;
  const start =
    view === "day" ? day : addCalendarDays(first, -dayOfWeek(first));
  const length =
    view === "day"
      ? 1
      : view === "week"
        ? 7
        : Math.ceil(calendarDaysBetween(start, monthStart(day, 1)) / 7) * 7;
  const days = Array.from({ length }, (_, i) => addCalendarDays(start, i));
  const shift = (n: number) =>
    view === "month" ? monthStart(day, n) : addCalendarDays(day, length * n);
  return {
    days,
    prev: shift(-1),
    next: shift(1),
    scheduledRange: {
      from: startOfCalendarDay(start),
      until: startOfCalendarDay(addCalendarDays(start, length)),
    },
  };
}
