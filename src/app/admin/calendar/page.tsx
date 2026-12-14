import { createClient } from "@/lib/supabase/server";
import { DispatchBoard } from "./dispatch-board";
import { color, totals, type Plan } from "./planning";
import { formatCents } from "@/lib/money";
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
  const response = repo.isDemo
    ? null
    : await (
        await createClient()
      ).rpc("office_plan", {
        p_from: scheduledRange.from.toISOString(),
        p_until: scheduledRange.until.toISOString(),
      });
  if (response?.error) throw Error("Could not verify dispatch availability.");
  const plan: Plan = response?.data ?? {};
  const slots =
    !repo.isDemo && view === "day"
      ? await (await createClient()).rpc("office_openings", { p_day: day })
      : null;
  if (slots?.error) throw Error("Unable to verify available times.");
  const openings: {
    zip: string;
    starts: { start: string; minutes: number }[];
  }[] = slots?.data ?? [];
  const summary = totals(jobs, plan);
  const rows = jobs
    .filter((j) => plan[j.id]?.choices.length)
    .map((j) => ({
      id: j.id,
      label:
        time.format(j.scheduledStart!) +
        " · " +
        j.customerName +
        " · " +
        j.city,
    }));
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
        ? date.formatRange(
            scheduledRange.from,
            startOfCalendarDay(days[6] ?? day),
          )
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
      <div className="flex flex-wrap gap-4 mb-4 text-sm">
        <Link className="underline" href="/admin/bookings">
          Manage automatic ZIPs
        </Link>
        <Link className="underline" href="/admin/dispatch">
          Review matching and offers
        </Link>
      </div>
      {view === "day" && !repo.isDemo && (
        <>
          <div className="grid grid-cols-3 gap-2 mb-3">
            {[
              ["Booked value", formatCents(summary.booked)],
              ["Est. labor", formatCents(summary.labor)],
              ["Unassigned", summary.missing],
            ].map(([label, value]) => (
              <div key={label} className="card p-3">
                <p className="text-xs">{label}</p>
                <strong className="text-lg">{value}</strong>
              </div>
            ))}
          </div>
          <p className="text-xs mb-3">
            Labor includes estimated on-site wages per employee and recorded
            contractor payouts. Excludes travel, benefits and overtime.{" "}
            {summary.unknown > 0 ? "Some labor costs are unavailable." : ""}
          </p>
          {openings.length > 0 && (
            <details className="card p-4 mb-4">
              <summary className="cursor-pointer font-semibold">
                Available starts by ZIP · {openings.length} areas
              </summary>
              <p className="text-sm mt-2">
                Each time shows the longest available shift segment. These are
                alternatives and may use the same employee. Home-specific
                restrictions apply at booking.
              </p>
              {openings.map((area) => (
                <div className="mt-3" key={area.zip}>
                  <strong>{area.zip}</strong>
                  <div className="flex flex-wrap gap-2 mt-2">
                    {area.starts.length
                      ? area.starts.map((slot) => (
                          <span
                            key={slot.start}
                            className="rounded-lg bg-teal-50 p-2 text-sm text-teal-900"
                          >
                            {time.format(new Date(slot.start))} · {slot.minutes}{" "}
                            min
                          </span>
                        ))
                      : "No openings in the 21-day booking window for this date."}
                  </div>
                </div>
              ))}
            </details>
          )}
          {rows.length > 0 ? (
            <DispatchBoard plan={plan} rows={rows} />
          ) : (
            <p className="text-sm mb-3">
              No eligible direct moves. Check shifts and open offers in
              Matching.
            </p>
          )}
        </>
      )}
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
                  const crew = plan[j.id]?.crew;
                  const missing =
                    crew?.length === 0 &&
                    !["complete", "canceled"].includes(j.status);
                  const start = time.format(j.scheduledStart!),
                    status = JOB_LABELS[j.status] ?? j.status;
                  const detail = [
                    start,
                    j.customerName,
                    SERVICE_LABELS[j.service],
                    j.city,
                    ...(crew ?? []).map((c) => c.name),
                    status,
                  ].join(" · ");
                  return (
                    <Link
                      key={j.id}
                      title={detail}
                      aria-label={detail}
                      href={"/admin/visits/" + j.id}
                      style={
                        j.status === "canceled"
                          ? undefined
                          : missing
                            ? {
                                borderLeftColor: "#be123c",
                                background: "#fff1f2",
                                color: "#9f1239",
                              }
                            : crew?.[0]
                              ? { borderLeftColor: color(crew[0].id) }
                              : undefined
                      }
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
                          {crew?.length ? (
                            <strong>
                              {crew.map((c) => c.name).join(", ")}
                            </strong>
                          ) : missing ? (
                            <strong>Unassigned</strong>
                          ) : null}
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
