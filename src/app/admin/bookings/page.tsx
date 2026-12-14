import Link from "next/link";
import { redirect } from "next/navigation";
import { revalidatePath } from "next/cache";
import { getRepository } from "@/lib/data";
import { createClient } from "@/lib/supabase/server";
import {
  windowInput,
  type OfficeCalendar,
  type WindowRow,
} from "@/lib/booking/calendar";
import { formatDateTimeInZone, toLocalInputValue } from "@/lib/time/zone";
import { formatCents } from "@/lib/money";

export const dynamic = "force-dynamic";
const path = "/admin/bookings";
async function zone(form: FormData) {
  "use server";
  const db = await createClient();
  const { error } = await db.rpc("set_smart_zone", {
    p_zip: String(form.get("zip")).trim(),
    p_enabled: form.get("mode") === "auto",
  });
  revalidatePath("/customer/book");
  revalidatePath(path);
  redirect(path + (error ? "?result=failed" : "?result=saved"));
}
async function publish(data: FormData) {
  "use server";
  const args = windowInput(data);
  if (!args) redirect(path + "?result=invalid");
  const db = await createClient();
  const { error } = await db.rpc("publish_booking_window", args);
  if (error) redirect(path + "?result=failed");
  revalidatePath(path);
  revalidatePath("/customer/book");
  redirect(path + "?result=saved");
}
const field = "block w-full rounded-lg border border-line bg-white p-3 mt-1";
export default async function Bookings({
  searchParams,
}: {
  searchParams: Promise<{ result?: string }>;
}) {
  const repo = await getRepository();
  if (repo.isDemo)
    return (
      <p>
        Availability needs a connected office account. Preview changes are
        disabled.
      </p>
    );
  const db = await createClient();
  if ((await repo.getCurrentProfile())?.role !== "admin") redirect("/login");
  const { data, error } = await db.rpc("smart_calendar");
  if (error || !data) throw Error("Unable to load the booking calendar.");
  const { visits, zones, smart = [] } = data as OfficeCalendar;
  const windows = data.windows as (WindowRow & {
    open: number;
    taken: number;
  })[];
  const { result } = await searchParams;
  return (
    <div className="space-y-7">
      <header>
        <h1 className="text-3xl font-semibold text-navy">Online bookings</h1>
        <p className="mt-2 text-ink-2">
          Dallas time · First visits from Client accounts
        </p>
        <nav className="flex flex-wrap gap-4 mt-3 underline">
          {[
            "leads",
            "schedule",
            "dispatch",
            "review",
            "invoices",
            "payments",
          ].map((name) => (
            <Link key={name} className="capitalize" href={"/admin/" + name}>
              {name}
            </Link>
          ))}
        </nav>
      </header>
      <section className="card p-5 space-y-3">
        <h2 className="text-xl font-semibold">Smart scheduling</h2>
        <p className="text-sm">
          Automatic ZIPs use employee shifts and travel buffers for the first
          visit. This overrides published openings. Verify all outside
          appointments and shifts before turning it on. Switching back restores
          published times or manual requests.
        </p>
        <p className="font-semibold">
          Automatic ZIPs · {smart.join(", ") || "None"}
        </p>
        <form action={zone} className="flex items-end gap-3 flex-wrap">
          <label>
            Service ZIP
            <input
              required
              pattern="[0-9]{5}"
              inputMode="numeric"
              name="zip"
              className={field}
            />
          </label>
          <button className="primary-action" name="mode" value="auto">
            Use employee shifts
          </button>
          <button className="secondary-action" name="mode" value="manual">
            Return to manual
          </button>
        </form>
      </section>
      <section className="card p-5">
        <h2 className="text-xl font-semibold">Publish availability</h2>
        <p className="my-3 text-sm">
          Reserve staff on the schedule first. Publishing switches this ZIP to
          listed starts only, even after they sell out. Other ZIPs accept manual
          requests. Enter total capacity including reserved visits. Closing
          preserves existing visits. Check staffing before reopening
          cancellations.
        </p>
        <form
          action={publish}
          className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4"
        >
          <label>
            Service ZIP
            <input
              className={field}
              name="zip"
              required
              pattern="[0-9]{5}"
              inputMode="numeric"
            />
          </label>
          <label>
            Start in Dallas
            <input
              className={field}
              name="start"
              type="datetime-local"
              required
            />
          </label>
          <label>
            Minutes available
            <input
              className={field}
              name="minutes"
              type="number"
              min="30"
              max="720"
              required
            />
          </label>
          <label>
            Total capacity
            <input
              className={field}
              name="open"
              type="number"
              min="0"
              max="50"
              defaultValue="1"
              required
            />
          </label>
          <button className="primary-action">Save availability</button>
        </form>
        {result && (
          <p role="status" className="mt-3">
            {result === "saved"
              ? "Availability saved."
              : "Could not save. Check the ZIP, future date within one year, and duration. Reserved visits keep their original duration."}
          </p>
        )}
        <p className="mt-4 text-sm">
          ZIPs using published times · {zones.join(", ") || "None yet"}
        </p>
      </section>
      <section>
        <h2 className="text-xl font-semibold">Upcoming windows</h2>
        {!windows.length && (
          <p className="mt-3">No future windows published.</p>
        )}
        {windows.map((w) => (
          <form
            action={publish}
            key={w.zip + w.start}
            className="flex flex-wrap items-center gap-4 border-b border-line py-4"
          >
            <strong>
              {w.zip} · {formatDateTimeInZone(new Date(w.start))}
            </strong>
            <span>
              {w.minutes} min · {w.taken} reserved · {w.open} open
            </span>
            <input type="hidden" name="zip" value={w.zip} />
            <input
              type="hidden"
              name="start"
              value={toLocalInputValue(new Date(w.start))}
            />
            <input type="hidden" name="minutes" value={w.minutes} />
            <input type="hidden" name="open" value="0" />
            {w.open > 0 && (
              <button className="secondary-action ml-auto">
                Close openings
              </button>
            )}
          </form>
        ))}
      </section>
      <section>
        <h2 className="text-xl font-semibold">
          Upcoming and recently booked visits
        </h2>
        <p className="text-sm mt-2">
          Includes requests saved in the last 30 days. Open a visit to review
          matching and service details.
        </p>
        {!visits.length && <p className="mt-4">No bookings to review.</p>}
        {visits.map((v) => (
          <Link
            key={v.id}
            href={"/admin/visits/" + v.id}
            className="flex flex-wrap justify-between gap-3 border-b border-line py-4"
          >
            <span>
              <strong className="underline">{v.client}</strong> · {v.zip} ·{" "}
              {formatDateTimeInZone(new Date(v.start))}
            </span>
            <span>
              {v.service} · {v.freq.replaceAll("_", " ")} ·{" "}
              {formatCents(v.cents)} · {v.status} ·{" "}
              {v.reserved ? "Reserved at booking" : "Manual request"}
            </span>
          </Link>
        ))}
      </section>
    </div>
  );
}
