import { createServerFn } from "@tanstack/react-start";
import { z } from "zod";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";

type Admin = Awaited<typeof import("@/integrations/supabase/client.server")>["supabaseAdmin"];

async function purgeUser(supabaseAdmin: Admin, id: string) {
  // Owned rows that don't cascade from profiles
  await supabaseAdmin.from("cart").delete().eq("user_id", id);
  await supabaseAdmin.from("wishlist").delete().eq("user_id", id);
  await supabaseAdmin.from("notifications").delete().eq("user_id", id);
  await supabaseAdmin.from("messages").delete().eq("sender_id", id);
  // Chats are shared: keep any thread the other person wrote in, and only
  // remove threads that are left empty once this account's messages are gone.
  const [asBuyer, asSeller] = await Promise.all([
    supabaseAdmin.from("conversations").select("id").eq("buyer_id", id),
    supabaseAdmin.from("conversations").select("id").eq("seller_id", id),
  ]);
  const convoIds = [...(asBuyer.data ?? []), ...(asSeller.data ?? [])].map((c) => c.id);
  for (let i = 0; i < convoIds.length; i += 100) {
    const chunk = convoIds.slice(i, i + 100);
    const { data: kept, error: keptError } = await supabaseAdmin
      .from("messages")
      .select("conversation_id")
      .in("conversation_id", chunk);
    if (keptError) continue;
    const inUse = new Set((kept ?? []).map((m) => m.conversation_id));
    const empty = chunk.filter((c) => !inUse.has(c));
    if (empty.length) await supabaseAdmin.from("conversations").delete().in("id", empty);
  }
  await supabaseAdmin.from("reports").delete().eq("reporter_id", id);
  await supabaseAdmin.from("ratings").delete().eq("reviewer_id", id);
  await supabaseAdmin.from("user_roles").delete().eq("user_id", id);
  // profiles cascade → listings, listing_images, ratings received, admin logs
  await supabaseAdmin.from("profiles").delete().eq("id", id);
  const { error } = await supabaseAdmin.auth.admin.deleteUser(id);
  if (error && !/not found/i.test(error.message)) throw new Error(error.message);
}

/** Permanently deletes the signed-in student's own account. */
export const deleteOwnAccount = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .handler(async ({ context }) => {
    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    await purgeUser(supabaseAdmin, context.userId);
    return { ok: true };
  });

/** Admin-only: permanently deletes student accounts. */
export const deleteStudentAccounts = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input: { ids: string[] }) =>
    z.object({ ids: z.array(z.string().uuid()).min(1, "No students selected").max(100) }).parse(input),
  )
  .handler(async ({ data, context }) => {
    const { data: isAdmin, error: roleError } = await context.supabase.rpc("has_role", {
      _user_id: context.userId,
      _role: "admin",
    });
    if (roleError) throw new Error(roleError.message);
    if (!isAdmin) throw new Error("Forbidden");
    if (data.ids.includes(context.userId)) throw new Error("You cannot delete your own admin account");

    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    for (const id of data.ids) await purgeUser(supabaseAdmin, id);
    return { deleted: data.ids.length };
  });

/** Admin-only: resolves student ids to their sign-up email addresses. */
export const getStudentEmails = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((input: { ids: string[] }) =>
    z.object({ ids: z.array(z.string().uuid()).max(500) }).parse({ ids: input?.ids ?? [] }),
  )
  .handler(async ({ data, context }) => {
    const { data: isAdmin, error: roleError } = await context.supabase.rpc("has_role", {
      _user_id: context.userId,
      _role: "admin",
    });
    if (roleError) throw new Error(roleError.message);
    if (!isAdmin) throw new Error("Forbidden");
    if (data.ids.length === 0) return {} as Record<string, string>;

    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    const wanted = new Set(data.ids);
    const emails: Record<string, string> = {};
    for (let page = 1; page <= 10; page += 1) {
      const { data: list, error } = await supabaseAdmin.auth.admin.listUsers({ page, perPage: 200 });
      if (error) throw new Error(error.message);
      for (const u of list.users) if (wanted.has(u.id) && u.email) emails[u.id] = u.email;
      if (list.users.length < 200) break;
    }
    return emails;
  });
