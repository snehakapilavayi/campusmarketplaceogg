import { supabase } from "@/integrations/supabase/client";

export const LISTING_PHOTO_BUCKET = "listing-photos";
export const LISTING_PHOTO_PREFIX = "/api/public/listing-photo/";

/** Address stored for a listing photo. It only serves the file while the listing is live. */
export const listingPhotoUrl = (path: string) => `${LISTING_PHOTO_PREFIX}${path}`;

/**
 * Photos of listings that aren't live (pending, rejected, sold, archived) are not served
 * publicly. The seller and moderators can still open them, so when such a photo fails to
 * load we swap in a short-lived private link, which storage only grants to those people.
 */
export function installListingPhotoFallback() {
  window.addEventListener(
    "error",
    (e) => {
      const img = e.target;
      if (!(img instanceof HTMLImageElement) || img.dataset["photoRetried"]) return;
      const at = img.src.indexOf(LISTING_PHOTO_PREFIX);
      if (at === -1) return;
      img.dataset["photoRetried"] = "1";
      const path = decodeURIComponent(img.src.slice(at + LISTING_PHOTO_PREFIX.length).split("?")[0] ?? "");
      void supabase.storage
        .from(LISTING_PHOTO_BUCKET)
        .createSignedUrl(path, 60 * 60)
        .then(({ data }) => {
          if (data?.signedUrl) img.src = data.signedUrl;
        });
    },
    true,
  );
}
