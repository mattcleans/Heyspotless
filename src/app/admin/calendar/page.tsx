import Link from "next/link";
import { getRepository } from "@/lib/data";
import { SERVICE_LABELS } from "@/lib/pricing/price-book";
import { JOB_LABELS } from "@/lib/experience/schedule";
import {
  BUSINESS_TIME_ZONE,
  todayIn,
  toCalendarDate,
  startOfCalendarDay,
  type CalendarDate,
} from "@/lib/time/zone";
import { period, type View } from "./range";
import styles from "./calendar.module.css";

export const dynamic = "force-dynamic";
export const metadata = { title: "Calendar | Hey Spotless management" };
const fmt = (options: Intl.DateTimeFormatOptions) =>
  new Intl.DateTimeFormat("en-US", {
    timeZone: BUSINESS_TIME_ZONE,
    ...options,
  });
const time = fmt({ hour: "numeric", minute: "2-digit" });
const date = fmt({ month: "short", day: "numeric", year: "numeric" });
const url = (view: View, day: string) =>
  `/admin/calendar?view=${view}&date=${day}`;
const views = ["day", "week", "month"] as const;
const tones: Record<string, string> = {
  assigned: "blue",
  complete: "green",
  in_progress: "purple",
  canceled: "gray",
};
export default async function Calendar({
  searchParams,
}: {
  searchParams: Promise<{ view?: string; date?: string }>;
}) {
  const q = await searchParams,
    today = todayIn(),
    day = toCalendarDate(q.date) ?? today;
  const view = views.find((v) => v === q.view) ?? "week";
  const { days, prev, next, scheduledRange } = period(day, view);
  const repo = await getRepository();
  const jobs = (await repo.listJobs({ scheduledRange })).sort(
    (a, b) => Number(a.scheduledStart) - Number(b.scheduledStart),
  );
  const groups = new Map<CalendarDate, typeof jobs>();
  for (const job of jobs) {
    if (!job.scheduledStart) continue;
    const key = todayIn(BUSINESS_TIME_ZONE, job.scheduledStart);
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key)!.push(job);
  }
  const title =
    view === "month"
      ? fmt({ month: "long", year: "numeric" }).format(startOfCalendarDay(day))
      : view === "week"
        ? date.formatRange(scheduledRange.from, startOfCalendarDay(days[6] ?? day))
        : fmt({
            weekday: "long",
            month: "long",
            day: "numeric",
            year: "numeric",
          }).format(scheduledRange.from);
  const total = days.reduce(
    (n, d) =>
      n +
      (view === "month" && day.slice(0, 7) !== d.slice(0, 7)
        ? 0
        : (groups.get(d)?.length ?? 0)),
    0,
  );
  return (
    <div className={styles.root}>
      <header className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-3xl font-semibold tracking-tight text-navy">
            Calendar
          </h1>
          <p className="mt-1 text-sm text-ink-2">
            Dallas time · {total} {total === 1 ? "visit" : "visits"} this {view}
          </p>
        </div>
        <div className="flex flex-wrap gap-2">
          <Link href="/admin/schedule" className="secondary-action">
            Schedule list
          </Link>
          <Link href="/admin/customers" className="primary-action">
            Book a customer
          </Link>
        </div>
      </header>
      <div className={styles.toolbar}>
        <div className="flex items-center gap-1">
          <Link aria-label={"Previous " + view} href={url(view, prev)}>
            ‹
          </Link>
          <Link href={url(view, today)}>Today</Link>
          <Link aria-label={"Next " + view} href={url(view, next)}>
            ›
          </Link>
        </div>
        <h2 className="text-xl font-semibold text-navy">{title}</h2>
        <nav aria-label="Calendar view">
          {views.map((v) => (
            <Link
              key={v}
              aria-current={view === v ? "page" : undefined}
              href={url(v, day)}
            >
              {v}
            </Link>
          ))}
        </nav>
      </div>
      <div className={styles.legend}>
        {["scheduled", "assigned", "in_progress", "complete", "canceled"].map(
          (s) => (
            <span key={s} data-tone={tones[s]}>
              {JOB_LABELS[s]}
            </span>
          ),
        )}
      </div>
      <div className={styles.scroll}>
        <div
          className={view === "day" ? styles.single : styles.grid}
          data-view={view}
        >
          {view !== "day" &&
            ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"].map((d) => (
              <div key={d} className={styles.weekday}>
                {d}
              </div>
            ))}
          {days.map((d) => {
            const visits = groups.get(d) ?? [],
              outside = view === "month" && day.slice(0, 7) !== d.slice(0, 7);
            const label = date.format(startOfCalendarDay(d));
            return (
              <section
                key={d}
                aria-label={label}
                className={styles.cell}
                data-outside={outside}
                data-today={d === today}
              >
                {view !== "day" && (
                  <Link
                    className={styles.date}
                    href={url("day", d)}
                    aria-label={label + ", " + visits.length + " visits"}
                  >
                    <strong>{Number(d.slice(-2))}</strong>
                    {visits.length > 0 && <small>{visits.length}</small>}
                  </Link>
                )}
                {!visits.length && view !== "month" && (
                  <p className="p-3 text-sm text-ink-2">No visits</p>
                )}
                {visits.slice(0, view === "month" ? 3 : undefined).map((j) => {
                  const start = time.format(j.scheduledStart!),
                    status = JOB_LABELS[j.status] ?? j.status;
                  const detail = [
                    start,
                    j.customerName,
                    SERVICE_LABELS[j.service],
                    j.city,
                    status,
                  ].join(" · ");
                  return (
                    <Link
                      key={j.id}
                      title={detail}
                      aria-label={detail}
                      href={"/admin/visits/" + j.id}
                      className={styles.event}
                      data-tone={tones[j.status]}
                    >
                      <b>
                        {start}
                        {view === "day" &&
                          j.scheduledEnd &&
                          " – " + time.format(j.scheduledEnd)}
                      </b>{" "}
                      <strong>{j.customerName}</strong>
                      {view !== "month" && (
                        <>
                          <span>
                            {SERVICE_LABELS[j.service]} · {j.city}
                          </span>
                          <span>{status}</span>
                        </>
                      )}
                    </Link>
                  );
                })}
                {view === "month" && visits.length > 3 && (
                  <Link
                    className="block p-1 text-xs font-semibold underline"
                    href={url("day", d)}
                  >
                    +{visits.length - 3} more
                  </Link>
                )}
              </section>
            );
          })}
        </div>
      </div>
      <p className="mt-4 text-sm text-ink-2">
        Visits appear on their start date.{" "}
        <Link className="underline" href="/admin/schedule">
          Review visits awaiting a time
        </Link>
      </p>
    </div>
  );
}
