import { createFileRoute } from "@tanstack/react-router";
import { createClient } from "@supabase/supabase-js";
import type { Database } from "@/integrations/supabase/types";

const PHOTO_PATH = /^[0-9a-f-]{36}\/[0-9a-f-]{36}\.[a-z0-9]{2,5}$/i;
const LINK_SECONDS = 300;

const notFound = () => new Response("Not found", { status: 404, headers: { "Cache-Control": "no-store" } });

/**
 * Serves a listing photo only while its listing is live on the market.
 * The stored address never expires, but it stops working as soon as the listing
 * is sold, archived, rejected or removed; the link it hands out lasts minutes.
 */
export const Route = createFileRoute("/api/public/listing-photo/$")({
  server: {
    handlers: {
      GET: async ({ params }) => {
        const path = params._splat ?? "";
        if (!PHOTO_PATH.test(path)) return notFound();

        // Visibility check runs as a signed-out visitor, so the database's own
        // "live listings only" rule decides whether this photo may be shown.
        const key = process.env["SUPABASE_PUBLISHABLE_KEY"]!;
        const supabasePublic = createClient<Database>(process.env["SUPABASE_URL"]!, key, {
          auth: { persistSession: false, autoRefreshToken: false },
          global: {
            fetch: (input, init) => {
              const h = new Headers(init?.headers);
              if (key.startsWith("sb_") && h.get("Authorization") === `Bearer ${key}`) h.delete("Authorization");
              h.set("apikey", key);
              return fetch(input, { ...init, headers: h });
            },
          },
        });
        const { data: rows } = await supabasePublic
          .from("listing_images")
          .select("id")
          .eq("url", `/api/public/listing-photo/${path}`)
          .limit(1);
        if (!rows?.length) return notFound();

        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        const { data: signed } = await supabaseAdmin.storage
          .from("listing-photos")
          .createSignedUrl(path, LINK_SECONDS);
        if (!signed?.signedUrl) return notFound();

        return new Response(null, {
          status: 302,
          headers: { Location: signed.signedUrl, "Cache-Control": `public, max-age=${LINK_SECONDS - 60}` },
        });
      },
    },
  },
});
