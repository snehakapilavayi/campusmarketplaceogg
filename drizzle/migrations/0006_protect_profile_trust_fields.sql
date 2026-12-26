CREATE OR REPLACE FUNCTION public.protect_profile_trust_fields()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $$
BEGIN
  -- Only direct app requests are restricted; internal functions and the backend run as other roles.
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;

  IF public.has_role(auth.uid(), 'admin'::public.app_role)
     OR public.has_role(auth.uid(), 'super_admin'::public.app_role) THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    RAISE EXCEPTION 'Profiles are created automatically at sign-up.' USING ERRCODE = '42501';
  END IF;

  IF public.is_college_admin_of(OLD.college_id) THEN
    -- College admins manage their students but cannot move them to another college.
    NEW.college_id := OLD.college_id;
    RETURN NEW;
  END IF;

  NEW.verification := OLD.verification;
  NEW.swapcoin_rating := OLD.swapcoin_rating;
  NEW.ratings_count := OLD.ratings_count;
  NEW.sales_count := OLD.sales_count;
  NEW.transactions_count := OLD.transactions_count;
  NEW.trusted_seller := OLD.trusted_seller;
  NEW.suspended := OLD.suspended;
  NEW.account_type := OLD.account_type;
  NEW.college_id := OLD.college_id;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS profiles_protect_trust_fields ON public.profiles;
CREATE TRIGGER profiles_protect_trust_fields
BEFORE INSERT OR UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.protect_profile_trust_fields();