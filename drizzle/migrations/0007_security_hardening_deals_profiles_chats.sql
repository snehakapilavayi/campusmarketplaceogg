-- ---------------------------------------------------------------- roles
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role public.app_role)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path TO 'public'
AS $$
  SELECT CASE
    WHEN _user_id = auth.uid() OR current_user NOT IN ('authenticated', 'anon')
      THEN private.has_role(_user_id, _role)
    ELSE false
  END;
$$;

-- ---------------------------------------------------------------- who may see a profile card
CREATE OR REPLACE FUNCTION private.can_view_profile(_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT _id IS NOT NULL AND (
    _id = auth.uid()
    OR EXISTS (SELECT 1 FROM public.listings l WHERE l.seller_id = _id AND l.status = 'approved')
    OR (auth.uid() IS NOT NULL AND (
      private.has_role(auth.uid(), 'admin') OR private.has_role(auth.uid(), 'super_admin')
      OR private.admin_college(auth.uid()) = (SELECT p.college_id FROM public.profiles p WHERE p.id = _id)
      OR EXISTS (SELECT 1 FROM public.conversations c
                 WHERE (c.buyer_id = auth.uid() AND c.seller_id = _id) OR (c.seller_id = auth.uid() AND c.buyer_id = _id))
      OR EXISTS (SELECT 1 FROM public.listings l
                 WHERE l.status = 'completed'
                   AND ((l.seller_id = auth.uid() AND l.buyer_id = _id) OR (l.buyer_id = auth.uid() AND l.seller_id = _id)))
    ))
  );
$$;
REVOKE ALL ON FUNCTION private.can_view_profile(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_public_profile_cards(_ids uuid[])
RETURNS TABLE(id uuid, full_name text, avatar_url text)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT c.id, c.full_name, c.avatar_url
  FROM private.public_profile_cards(_ids) c
  WHERE private.can_view_profile(c.id);
$$;

CREATE OR REPLACE FUNCTION public.get_public_seller_card(_id uuid)
RETURNS TABLE(id uuid, full_name text, avatar_url text, swapcoin_rating numeric, verification public.verification_status, campus text, ratings_count integer, sales_count integer)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT * FROM private.public_seller_card(_id) WHERE private.can_view_profile(_id);
$$;

CREATE OR REPLACE FUNCTION public.get_swapcoin_summary(_id uuid)
RETURNS TABLE(avg_swapcoins numeric, review_count integer, communication numeric, accuracy numeric, experience numeric, completed_swaps integer, completed_sales integer, recent jsonb)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT
    COALESCE(round(avg(r.swapcoins)::numeric,1),0), count(r.id)::int,
    COALESCE(round(avg(r.communication)::numeric,1),0), COALESCE(round(avg(r.accuracy)::numeric,1),0), COALESCE(round(avg(r.experience)::numeric,1),0),
    (SELECT count(*)::int FROM public.listings l WHERE private.can_view_profile(_id) AND l.status='completed' AND (l.seller_id=_id OR l.buyer_id=_id)),
    (SELECT count(*)::int FROM public.listings l WHERE private.can_view_profile(_id) AND l.status='completed' AND l.seller_id=_id),
    COALESCE((SELECT jsonb_agg(x) FROM (
      SELECT rr.review, rr.swapcoins, rr.created_at, p.full_name AS reviewer_name
      FROM public.ratings rr JOIN public.profiles p ON p.id = rr.reviewer_id
      WHERE private.can_view_profile(_id) AND rr.reviewed_id=_id AND NOT rr.hidden AND rr.review IS NOT NULL AND length(trim(rr.review))>0
      ORDER BY rr.created_at DESC LIMIT 5) x), '[]'::jsonb)
  FROM public.ratings r WHERE r.reviewed_id=_id AND NOT r.hidden AND private.can_view_profile(_id);
$$;

-- ---------------------------------------------------------------- read rules
DROP POLICY IF EXISTS "profiles scoped read" ON public.profiles;
CREATE POLICY "profiles scoped read" ON public.profiles FOR SELECT TO authenticated
  USING (id = auth.uid() OR public.has_role(auth.uid(), 'admin'::public.app_role));

DROP POLICY IF EXISTS "ratings involved read" ON public.ratings;
CREATE POLICY "ratings involved read" ON public.ratings FOR SELECT TO authenticated
  USING (auth.uid() = reviewer_id OR (auth.uid() = reviewed_id AND NOT hidden) OR public.has_role(auth.uid(), 'admin'::public.app_role));

DROP POLICY IF EXISTS "categories public read" ON public.categories;
CREATE POLICY "categories public read" ON public.categories FOR SELECT TO public USING (active);

DROP POLICY IF EXISTS "banners public read" ON public.event_banners;
CREATE POLICY "banners public read" ON public.event_banners FOR SELECT TO public
  USING (active
    AND (starts_at IS NULL OR starts_at <= (now() AT TIME ZONE 'Asia/Kolkata')::date)
    AND (ends_at IS NULL OR ends_at >= (now() AT TIME ZONE 'Asia/Kolkata')::date));

-- ---------------------------------------------------------------- listings: what a seller may change
CREATE OR REPLACE FUNCTION public.guard_listing_changes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $$
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;
  IF public.has_role(auth.uid(), 'admin'::public.app_role) OR public.has_role(auth.uid(), 'super_admin'::public.app_role) THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.status NOT IN ('draft', 'pending', 'approved') THEN
      RAISE EXCEPTION 'A new listing can''t start as %.', NEW.status USING ERRCODE = '42501';
    END IF;
    NEW.buyer_id := NULL; NEW.sold_at := NULL; NEW.featured := false;
    NEW.rejection_reason := NULL; NEW.resubmit_by := NULL; NEW.removal_reason := NULL; NEW.rating_reminded_at := NULL;
    RETURN NEW;
  END IF;

  IF public.is_college_admin_of(OLD.college_id) THEN
    NEW.college_id := OLD.college_id;
    RETURN NEW;
  END IF;

  -- The seller editing their own listing.
  NEW.seller_id := OLD.seller_id; NEW.college_id := OLD.college_id; NEW.featured := OLD.featured;
  NEW.removal_reason := OLD.removal_reason; NEW.rejection_reason := OLD.rejection_reason; NEW.resubmit_by := OLD.resubmit_by;
  NEW.rating_reminded_at := OLD.rating_reminded_at; NEW.created_at := OLD.created_at;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF OLD.status = 'completed' THEN
      RAISE EXCEPTION 'A sold listing can''t be changed.' USING ERRCODE = '42501';
    END IF;
    -- Resubmitting a rejected listing sends it back for review.
    IF OLD.status = 'rejected' AND NEW.status IN ('approved', 'pending') THEN
      IF OLD.resubmit_by IS NOT NULL AND OLD.resubmit_by < now() THEN
        RAISE EXCEPTION 'The resubmission deadline has passed. Create a fresh listing instead.' USING ERRCODE = '42501';
      END IF;
      NEW.status := 'pending';
    ELSIF NEW.status = 'archived' THEN
      NULL;
    ELSIF NEW.status = 'completed' AND OLD.status IN ('approved', 'pending') THEN
      NULL;
    ELSIF NEW.status IN ('approved', 'pending') AND OLD.status = 'draft' THEN
      NULL;
    ELSIF NEW.status = 'approved' AND OLD.status = 'archived'
          AND OLD.removal_reason IS NULL AND OLD.rejection_reason IS NULL THEN
      NULL;
    ELSE
      RAISE EXCEPTION 'That change needs a moderator.' USING ERRCODE = '42501';
    END IF;
  END IF;

  IF NEW.status = 'completed' AND OLD.status <> 'completed' THEN
    NEW.sold_at := now();
    IF NEW.buyer_id IS NOT NULL AND (
         NEW.buyer_id = NEW.seller_id
         OR NOT EXISTS (SELECT 1 FROM public.conversations c
                        WHERE c.listing_id = NEW.id AND c.seller_id = NEW.seller_id AND c.buyer_id = NEW.buyer_id)) THEN
      RAISE EXCEPTION 'Pick a buyer who messaged you about this item.' USING ERRCODE = '42501';
    END IF;
  ELSE
    NEW.buyer_id := OLD.buyer_id; NEW.sold_at := OLD.sold_at;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS listings_a_guard ON public.listings;
CREATE TRIGGER listings_a_guard BEFORE INSERT OR UPDATE ON public.listings
FOR EACH ROW EXECUTE FUNCTION public.guard_listing_changes();

CREATE OR REPLACE FUNCTION public.set_listing_college()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  IF NEW.college_id IS NULL OR auth.uid() IS NOT NULL THEN
    SELECT college_id INTO NEW.college_id FROM public.profiles WHERE id = NEW.seller_id;
  END IF;
  RETURN NEW;
END; $$;

CREATE OR REPLACE FUNCTION public.set_report_college()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  IF NEW.college_id IS NULL OR auth.uid() IS NOT NULL THEN
    SELECT college_id INTO NEW.college_id FROM public.profiles WHERE id = NEW.reporter_id;
  END IF;
  RETURN NEW;
END; $$;

-- ---------------------------------------------------------------- ratings: who hid a review
CREATE OR REPLACE FUNCTION public.ratings_lock()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $$
BEGIN
  IF (NEW.reviewer_id, NEW.reviewed_id, NEW.listing_id, NEW.communication, NEW.accuracy, NEW.experience, NEW.swapcoins, NEW.review, NEW.created_at)
     IS DISTINCT FROM (OLD.reviewer_id, OLD.reviewed_id, OLD.listing_id, OLD.communication, OLD.accuracy, OLD.experience, OLD.swapcoins, OLD.review, OLD.created_at) THEN
    RAISE EXCEPTION 'Ratings can''t be edited.';
  END IF;
  IF current_user IN ('authenticated', 'anon') THEN
    IF NEW.hidden IS DISTINCT FROM OLD.hidden OR NEW.hidden_reason IS DISTINCT FROM OLD.hidden_reason THEN
      NEW.hidden_by := CASE WHEN NEW.hidden THEN auth.uid() ELSE NULL END;
    ELSE
      NEW.hidden_by := OLD.hidden_by;
    END IF;
  END IF;
  RETURN NEW;
END; $$;

-- ---------------------------------------------------------------- chats
CREATE OR REPLACE FUNCTION public.guard_conversation_changes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    NEW.buyer_id := OLD.buyer_id; NEW.seller_id := OLD.seller_id;
    NEW.listing_id := OLD.listing_id; NEW.created_at := OLD.created_at;
  END IF;
  RETURN NEW;
END; $$;

DROP TRIGGER IF EXISTS conversations_guard ON public.conversations;
CREATE TRIGGER conversations_guard BEFORE UPDATE ON public.conversations
FOR EACH ROW EXECUTE FUNCTION public.guard_conversation_changes();

CREATE OR REPLACE FUNCTION public.guard_message_changes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    IF TG_OP = 'INSERT' THEN
      NEW.created_at := now(); NEW.read_at := NULL;
    ELSE
      NEW.conversation_id := OLD.conversation_id; NEW.sender_id := OLD.sender_id;
      NEW.content := OLD.content; NEW.image_url := OLD.image_url; NEW.created_at := OLD.created_at;
    END IF;
  END IF;
  RETURN NEW;
END; $$;

DROP TRIGGER IF EXISTS messages_a_guard ON public.messages;
CREATE TRIGGER messages_a_guard BEFORE INSERT OR UPDATE ON public.messages
FOR EACH ROW EXECUTE FUNCTION public.guard_message_changes();

-- ---------------------------------------------------------------- audit log time
CREATE OR REPLACE FUNCTION public.stamp_admin_log()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    NEW.created_at := now();
  END IF;
  RETURN NEW;
END; $$;

DROP TRIGGER IF EXISTS admin_logs_stamp ON public.admin_logs;
CREATE TRIGGER admin_logs_stamp BEFORE INSERT ON public.admin_logs
FOR EACH ROW EXECUTE FUNCTION public.stamp_admin_log();

-- ---------------------------------------------------------------- moderation notices sent by the database
CREATE OR REPLACE FUNCTION public.notify_listing_moderation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE v_cat text; v_title text := left(NEW.title, 60);
BEGIN
  IF auth.uid() IS NULL OR auth.uid() = NEW.seller_id THEN
    RETURN NEW;
  END IF;
  IF NEW.status = 'approved' AND OLD.status <> 'approved' THEN
    INSERT INTO public.notifications (user_id, title, message, icon)
    VALUES (NEW.seller_id, 'Listing approved', '"' || v_title || '" is now live on the market.', '✅');
  ELSIF NEW.status = 'rejected' AND (OLD.status <> 'rejected' OR NEW.rejection_reason IS DISTINCT FROM OLD.rejection_reason) THEN
    INSERT INTO public.notifications (user_id, title, message, icon)
    VALUES (NEW.seller_id, 'Listing needs changes',
      '"' || v_title || '" was rejected: ' || COALESCE(NEW.rejection_reason, 'see My listings') || '.' ||
      CASE WHEN NEW.resubmit_by IS NOT NULL
        THEN ' Fix it and resubmit before ' || to_char(NEW.resubmit_by AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY') || '.'
        ELSE ' Edit and resubmit it any time.' END, '⚠️');
  ELSIF NEW.status = 'archived' AND NEW.removal_reason IS NOT NULL
        AND (OLD.status <> 'archived' OR NEW.removal_reason IS DISTINCT FROM OLD.removal_reason) THEN
    INSERT INTO public.notifications (user_id, title, message, icon)
    VALUES (NEW.seller_id, 'Listing removed', '"' || v_title || '" was removed by the moderation team: ' || NEW.removal_reason || '.', '🚩');
  ELSIF NEW.category_id IS DISTINCT FROM OLD.category_id AND NEW.category_id IS NOT NULL THEN
    SELECT name INTO v_cat FROM public.categories WHERE id = NEW.category_id;
    INSERT INTO public.notifications (user_id, title, message, icon)
    VALUES (NEW.seller_id, 'Listing recategorised', '"' || v_title || '" was moved to ' || COALESCE(v_cat, 'another category') || '.', '🏷️');
  END IF;
  RETURN NEW;
END; $$;

DROP TRIGGER IF EXISTS listings_notify_moderation ON public.listings;
CREATE TRIGGER listings_notify_moderation AFTER UPDATE ON public.listings
FOR EACH ROW EXECUTE FUNCTION public.notify_listing_moderation();

CREATE OR REPLACE FUNCTION public.notify_verification_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
  IF auth.uid() IS NULL OR auth.uid() = NEW.id OR NEW.verification IS NOT DISTINCT FROM OLD.verification THEN
    RETURN NEW;
  END IF;
  IF NEW.verification = 'verified' THEN
    INSERT INTO public.notifications (user_id, title, message, icon)
    VALUES (NEW.id, 'Your account is verified', 'You''re all set — your listings can now go live on SwapSpace.', '✅');
  ELSIF NEW.verification = 'rejected' THEN
    INSERT INTO public.notifications (user_id, title, message, icon)
    VALUES (NEW.id, 'Account verification declined', 'We couldn''t verify your account. Use Contact us if you think this is a mistake.', '⚠️');
  END IF;
  RETURN NEW;
END; $$;

DROP TRIGGER IF EXISTS profiles_notify_verification ON public.profiles;
CREATE TRIGGER profiles_notify_verification AFTER UPDATE OF verification ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.notify_verification_change();

DROP POLICY IF EXISTS "notifications college admin insert" ON public.notifications;

-- ---------------------------------------------------------------- admins can open photos of listings they moderate
DROP POLICY IF EXISTS "listing photos admin read" ON storage.objects;
CREATE POLICY "listing photos admin read" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'listing-photos' AND (
    public.has_role((SELECT auth.uid()), 'admin'::public.app_role)
    OR public.has_role((SELECT auth.uid()), 'super_admin'::public.app_role)
    OR public.is_college_admin_of((SELECT p.college_id FROM public.profiles p WHERE p.id::text = (storage.foldername(name))[1]))
  ));