type Person = { id: string; name: string; rate: number | null };
export type Plan = Record<
  string,
  {
    crew: (Person & { employee: boolean; payout: number })[];
    choices: (Person & {
      weekly: number;
      travel: number;
      guarantee: number;
      rate: number;
    })[];
    revision: number;
  }
>;
export function color(id: string) {
  let hash = 0;
  for (const ch of id) hash = (hash * 31 + ch.charCodeAt(0)) >>> 0;
  return "hsl(" + (hash % 360) + " 65% 35%)";
}
export function totals(
  rows: {
    id: string;
    status: string;
    priceCents: number;
    estimatedCleanMinutes: number;
  }[],
  plan: Plan,
) {
  let booked = 0,
    labor = 0,
    unknown = 0,
    missing = 0;
  for (const j of rows) {
    if (j.status === "canceled") continue;
    booked += j.priceCents;
    const crew = plan[j.id]?.crew ?? [];
    if (!crew.length) {
      unknown++;
      if (j.status !== "complete") missing++;
    }
    for (const c of crew) {
      if (!c.employee) labor += c.payout;
      else if (c.rate)
        labor += Math.round((c.rate * j.estimatedCleanMinutes) / 60);
      else unknown++;
    }
  }
  return { booked, labor, unknown, missing };
}
