import { toLocalInputValue, zonedTimeToUtc } from "@/lib/time/zone";
export type WindowRow = {
  home?: string;
  zip: string;
  start: string;
  minutes: number;
};
export type Calendar = {
  smart?: string[];
  zones: string[];
  windows: WindowRow[];
};
export type OfficeCalendar = Calendar & {
  visits: {
    id: string;
    client: string;
    reserved: boolean;
    zip: string;
    start: string;
    status: string;
    cents: number;
    service: string;
    freq: string;
  }[];
};
export function optionsForHome(
  calendar: Calendar,
  zip: string,
  minutes: number,
  home?: string,
) {
  const zone = zip.slice(0, 5);
  if (!calendar.zones.includes(zone)) return null;
  return calendar.windows
    .filter(
      (w) =>
        w.zip === zone && (!w.home || w.home === home) && w.minutes >= minutes,
    )
    .map((w) => toLocalInputValue(new Date(w.start)));
}
export function windowInput(data: FormData) {
  const zip = String(data.get("zip")).trim(),
    when = zonedTimeToUtc(String(data.get("start")));
  const minutes = Number(data.get("minutes")),
    open = Number(data.get("open"));
  if (
    !/^\d{5}$/.test(zip) ||
    !when.ok ||
    when.ambiguous ||
    !Number.isInteger(minutes) ||
    minutes < 30 ||
    minutes > 720 ||
    !data.get("open") ||
    !Number.isInteger(open) ||
    open < 0 ||
    open > 50
  )
    return null;
  return {
    p_zip: zip,
    p_start: when.date.toISOString(),
    p_minutes: minutes,
    p_open: open,
  };
}
