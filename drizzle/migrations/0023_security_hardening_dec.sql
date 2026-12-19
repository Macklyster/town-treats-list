-- 1. Reviews: users cannot set or change moderation status
CREATE OR REPLACE FUNCTION public.protect_review_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  IF auth.uid() IS NULL OR public.has_role(auth.uid(),'admin') THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.status := 'pending';
    NEW.rejection_reason := NULL;
  ELSE
    NEW.status := OLD.status;
    NEW.rejection_reason := OLD.rejection_reason;
  END IF;
  RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION public.protect_review_status() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS a00_protect_review_status ON public.offer_reviews;
CREATE TRIGGER a00_protect_review_status BEFORE INSERT OR UPDATE ON public.offer_reviews
  FOR EACH ROW EXECUTE FUNCTION public.protect_review_status();

DROP POLICY IF EXISTS "users update own pending reviews" ON public.offer_reviews;
CREATE POLICY "users update own pending reviews" ON public.offer_reviews
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = user_id AND status = 'pending'::review_status)
  WITH CHECK ((select auth.uid()) = user_id AND status = 'pending'::review_status);

-- 2. Events: only admins control "featured"
CREATE OR REPLACE FUNCTION public.protect_event_featured()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  IF auth.uid() IS NULL OR public.has_role(auth.uid(),'admin') THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN NEW.featured := false;
  ELSE NEW.featured := OLD.featured;
  END IF;
  RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION public.protect_event_featured() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS a01_protect_event_featured ON public.events;
CREATE TRIGGER a01_protect_event_featured BEFORE INSERT OR UPDATE ON public.events
  FOR EACH ROW EXECUTE FUNCTION public.protect_event_featured();

-- 3. Maintenance routines: not callable by visitors or signed-in users
REVOKE EXECUTE ON FUNCTION public.expire_past_due_offers() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.loyalty_expire_points() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.loyalty_expire_points() TO service_role;
GRANT EXECUTE ON FUNCTION public.expire_past_due_offers() TO service_role;

-- 4. Duty schedules: require a signed-in owner or admin
REVOKE EXECUTE ON FUNCTION public.duty_schedule_create(uuid, text, timestamptz, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.duty_schedule_create(uuid, text, timestamptz, timestamptz) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.duty_schedule_create(p_store_id uuid, p_category text, p_starts timestamp with time zone, p_ends timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_store record; v_limit int; v_count int; v_names text; v_id uuid; v_peak_at timestamptz;
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok',false,'error','forbidden'); END IF;
  SELECT * INTO v_store FROM public.stores WHERE id = p_store_id;
  IF v_store IS NULL THEN RETURN jsonb_build_object('ok',false,'error','store_not_found'); END IF;
  IF NOT (v_store.owner_id IS NOT DISTINCT FROM v_uid OR COALESCE(public.has_role(v_uid,'admin'), false)) THEN
    RETURN jsonb_build_object('ok',false,'error','forbidden');
  END IF;
  IF p_starts IS NULL OR p_ends IS NULL OR p_ends <= p_starts THEN RETURN jsonb_build_object('ok',false,'error','invalid_range'); END IF;
  IF p_ends < now() THEN RETURN jsonb_build_object('ok',false,'error','past_range'); END IF;
  IF p_ends - p_starts > interval '31 days' THEN RETURN jsonb_build_object('ok',false,'error','too_long'); END IF;
  IF NOT EXISTS (SELECT 1 FROM public.categories WHERE slug = p_category) THEN
    RETURN jsonb_build_object('ok',false,'error','invalid_category');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext(lower(v_store.city)||'|'||upper(v_store.state)||'|'||p_category));

  IF EXISTS (SELECT 1 FROM public.store_duty_schedules WHERE store_id = p_store_id AND active
             AND starts_at < p_ends AND ends_at > p_starts) THEN
    RETURN jsonb_build_object('ok',false,'error','own_overlap');
  END IF;

  v_limit := public.duty_limit_for(p_category);

  WITH others AS (
    SELECT d.store_id, d.starts_at, d.ends_at
    FROM public.store_duty_schedules d
    WHERE d.active AND d.store_id <> p_store_id
      AND lower(d.city) = lower(v_store.city) AND upper(d.state) = upper(v_store.state)
      AND d.category_slug = p_category
      AND d.starts_at < p_ends AND d.ends_at > p_starts
  ), points AS (
    SELECT p_starts AS t UNION SELECT starts_at FROM others WHERE starts_at > p_starts
  )
  SELECT p.t, count(DISTINCT o.store_id) INTO v_peak_at, v_count
  FROM points p JOIN others o ON o.starts_at <= p.t AND o.ends_at > p.t
  GROUP BY p.t ORDER BY count(DISTINCT o.store_id) DESC, p.t LIMIT 1;

  v_count := coalesce(v_count, 0);
  IF v_count >= v_limit THEN
    SELECT string_agg(DISTINCT s.name, ', ') INTO v_names
    FROM public.store_duty_schedules d JOIN public.stores s ON s.id = d.store_id
    WHERE d.active AND d.store_id <> p_store_id
      AND lower(d.city) = lower(v_store.city) AND upper(d.state) = upper(v_store.state)
      AND d.category_slug = p_category
      AND d.starts_at <= v_peak_at AND d.ends_at > v_peak_at;
    RETURN jsonb_build_object('ok',false,'error','limit_reached','limit',v_limit,'count',v_count,'stores',v_names,'at',v_peak_at);
  END IF;

  INSERT INTO public.store_duty_schedules(store_id, city, state, category_slug, starts_at, ends_at)
  VALUES (p_store_id, v_store.city, v_store.state, p_category, p_starts, p_ends)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'id',v_id);
END $function$;

-- 5. Loyalty configuration bounds
CREATE OR REPLACE FUNCTION public.validate_loyalty_config()
RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS $$
BEGIN
  IF TG_TABLE_NAME = 'loyalty_tiers' THEN
    IF NEW.multiplier IS NULL OR NEW.multiplier < 1 OR NEW.multiplier > 10 THEN
      RAISE EXCEPTION 'O multiplicador do nível deve ficar entre 1 e 10.';
    END IF;
    IF NEW.min_points < 0 THEN RAISE EXCEPTION 'Pontos mínimos não podem ser negativos.'; END IF;
    IF NEW.extra_discount_percent < 0 OR NEW.extra_discount_percent > 100 THEN
      RAISE EXCEPTION 'O desconto extra deve ficar entre 0 e 100%%.';
    END IF;
  ELSIF TG_TABLE_NAME = 'loyalty_programs' THEN
    IF NEW.cashback_percent IS NULL OR NEW.cashback_percent < 0 OR NEW.cashback_percent > 100 THEN
      RAISE EXCEPTION 'O cashback deve ficar entre 0 e 100%%.';
    END IF;
  ELSIF TG_TABLE_NAME = 'loyalty_rewards' THEN
    IF NEW.points_cost < 0 OR NEW.credit_cents < 0 THEN
      RAISE EXCEPTION 'Pontos e crédito da recompensa não podem ser negativos.';
    END IF;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_validate_loyalty_tiers ON public.loyalty_tiers;
CREATE TRIGGER trg_validate_loyalty_tiers BEFORE INSERT OR UPDATE ON public.loyalty_tiers
  FOR EACH ROW EXECUTE FUNCTION public.validate_loyalty_config();
DROP TRIGGER IF EXISTS trg_validate_loyalty_programs ON public.loyalty_programs;
CREATE TRIGGER trg_validate_loyalty_programs BEFORE INSERT OR UPDATE ON public.loyalty_programs
  FOR EACH ROW EXECUTE FUNCTION public.validate_loyalty_config();
DROP TRIGGER IF EXISTS trg_validate_loyalty_rewards ON public.loyalty_rewards;
CREATE TRIGGER trg_validate_loyalty_rewards BEFORE INSERT OR UPDATE ON public.loyalty_rewards
  FOR EACH ROW EXECUTE FUNCTION public.validate_loyalty_config();

-- 6. SEO overrides: content stays public, editor identity does not
REVOKE SELECT ON public.seo_overrides FROM anon, authenticated;
GRANT SELECT (id, entity_type, entity_key, city, title, description, keywords, image_url, created_at, updated_at)
  ON public.seo_overrides TO anon, authenticated;