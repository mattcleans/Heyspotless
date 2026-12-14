"use client";
import { useState, useTransition } from "react";
import { useRouter } from "next/navigation";
import { formatCents } from "@/lib/money";
import { move } from "./move";
import { color, type Plan } from "./planning";

export function DispatchBoard({
  rows,
  plan,
}: {
  rows: { id: string; label: string }[];
  plan: Plan;
}) {
  const [selected, setSelected] = useState(""),
    [error, setError] = useState("");
  const [pending, run] = useTransition();
  const router = useRouter();
  const active = plan[selected];
  function assign(job: string, id: string) {
    const visit = plan[job],
      choice = visit?.choices.find((c) => c.id === id);
    if (!choice || !visit || pending) return;
    if (
      !window.confirm(
        "Assign " +
          rows.find((r) => r.id === job)?.label +
          " to " +
          choice.name +
          "?" +
          (visit.crew.length
            ? " This replaces " + visit.crew[0]?.name + "."
            : ""),
      )
    )
      return;
    run(async () => {
      try {
        const ok = await move(
          job,
          id,
          visit.crew[0]?.id ?? null,
          visit.revision,
        );
        setError(
          ok
            ? "Assignment saved."
            : "Availability or assignment changed. Review the refreshed visit.",
        );
      } catch {
        setError(
          "Save could not be verified. Check the visit before retrying.",
        );
      }
      setSelected("");
      router.refresh();
    });
  }
  return (
    <section className="card p-4 my-4">
      <h2 className="font-semibold text-lg">Dispatch by employee</h2>
      <p className="text-sm mb-3">
        Choose or drag a visit to see eligible employees. Drop onto a name or
        select it to review the assignment.
      </p>
      <div className="grid gap-3 md:grid-cols-2">
        <div className="space-y-2">
          {rows.map(({ id, label }) => (
            <button
              key={id}
              type="button"
              disabled={pending}
              draggable={!pending}
              onDragStart={(e) => {
                e.dataTransfer.setData("text/plain", id);
                setSelected(id);
              }}
              onClick={() => setSelected(id)}
              aria-pressed={selected === id}
              className={
                "block w-full text-left p-3 rounded-xl border " +
                (selected === id ? "bg-teal-50 border-teal-700" : "border-line")
              }
            >
              <strong>{label}</strong>
              <br />
              {plan[id]?.crew[0]?.name || "Unassigned"} · Suggested{" "}
              {plan[id]?.choices[0]?.name}
            </button>
          ))}
        </div>
        <div className="space-y-2">
          {!active && (
            <p className="p-3 text-ink-2 text-sm">
              Select a visit to compare travel and guaranteed hours.
            </p>
          )}
          {active?.choices.map((c, i) => (
            <button
              key={c.id}
              disabled={pending}
              className="block text-left w-full p-3 rounded-xl border border-line hover:bg-teal-50"
              style={{ borderLeft: "5px solid " + color(c.id) }}
              onDragOver={(e) => e.preventDefault()}
              onDrop={(e) => {
                e.preventDefault();
                if (e.dataTransfer.getData("text/plain") === selected)
                  assign(selected, c.id);
              }}
              onClick={() => assign(selected, c.id)}
            >
              <strong>
                {c.name}
                {i === 0 ? " · Recommended" : ""}
              </strong>
              <span className="block text-sm">
                {c.travel} min travel allowance · {(c.weekly / 60).toFixed(1)} h
                scheduled this workweek ·{" "}
                {(Math.max(0, c.guarantee - c.weekly) / 60).toFixed(1)} h
                guaranteed remaining · {formatCents(c.rate)}/h
              </span>
            </button>
          ))}
        </div>
      </div>
      <p role="status">{pending ? "Saving…" : error}</p>
    </section>
  );
}
