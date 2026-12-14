"use server";
import { createClient } from "@/lib/supabase/server";
import { revalidatePath } from "next/cache";
export async function move(
  job: string,
  employee: string,
  old: string | null,
  revision: number,
) {
  const db = await createClient();
  const { error } = await db.rpc("office_dispatch", {
    p_job: job,
    p_employee: employee,
    p_old: old,
    p_revision: revision,
  });
  revalidatePath("/admin/calendar");
  revalidatePath("/customer/book");
  revalidatePath("/admin/visits/" + job);
  return !error;
}
