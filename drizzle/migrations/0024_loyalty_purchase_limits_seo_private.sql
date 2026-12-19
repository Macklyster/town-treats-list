CREATE OR REPLACE FUNCTION public.loyalty_validate_purchase(p_code text, p_amount_cents integer, p_use_credit_cents integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_store_id uuid;
  v_prog public.loyalty_programs;
  v_tok public.loyalty_checkin_tokens;
  v_m public.loyalty_memberships;
  v_pts int;
  v_cash int := 0;
  v_use int := 0;
  v_ledger uuid;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'auth_required'); END IF;
  IF p_amount_cents IS NULL OR p_amount_cents < 0 OR p_amount_cents > 5000000 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'invalid_amount');
  END IF;
  SELECT id INTO v_store_id FROM public.stores WHERE owner_id = v_uid ORDER BY created_at LIMIT 1;
  IF v_store_id IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'no_store'); END IF;
  SELECT * INTO v_prog FROM public.loyalty_programs WHERE store_id = v_store_id AND active;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'program_inactive'); END IF;

  SELECT * INTO v_tok FROM public.loyalty_checkin_tokens
    WHERE code = p_code AND used_at IS NULL AND expires_at > now() FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'invalid_code'); END IF;

  -- Anti-abuse: at most 5 validated purchases per customer, per store, per day (Brasilia time).
  IF (SELECT count(*) FROM public.loyalty_ledger
        WHERE store_id = v_store_id AND user_id = v_tok.user_id AND reason = 'purchase'
          AND created_at >= (date_trunc('day', now() AT TIME ZONE 'America/Sao_Paulo') AT TIME ZONE 'America/Sao_Paulo')) >= 5 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'daily_limit');
  END IF;

  UPDATE public.loyalty_checkin_tokens SET used_at = now(), used_by_store = v_store_id WHERE id = v_tok.id;

  SELECT * INTO v_m FROM public.loyalty_memberships WHERE store_id = v_store_id AND user_id = v_tok.user_id;
  v_use := LEAST(GREATEST(COALESCE(p_use_credit_cents, 0), 0), COALESCE(v_m.credit_cents, 0), p_amount_cents);

  v_pts := ROUND((p_amount_cents / 100.0) * public.loyalty_reason_points(v_store_id, 'purchase_per_real'))::int;
  v_cash := ROUND((p_amount_cents - v_use) * COALESCE(v_prog.cashback_percent, 0) / 100.0)::int;

  v_ledger := public.loyalty_award(v_tok.user_id, v_store_id, 'purchase', v_pts, 'token', v_tok.id,
    'purchase:' || v_tok.id, v_cash, NULL, p_amount_cents, true);

  SELECT * INTO v_m FROM public.loyalty_memberships WHERE store_id = v_store_id AND user_id = v_tok.user_id;

  IF v_use > 0 THEN
    INSERT INTO public.loyalty_ledger (store_id, user_id, membership_id, kind, points, credit_cents,
        amount_cents, reason, ref_type, ref_id, idempotency_key)
      VALUES (v_store_id, v_tok.user_id, v_m.id, 'debit', 0, -v_use, p_amount_cents, 'credit_used',
        'token', v_tok.id, 'credit_used:' || v_tok.id);
    UPDATE public.loyalty_memberships SET credit_cents = credit_cents - v_use, updated_at = now() WHERE id = v_m.id;
  END IF;

  UPDATE public.loyalty_memberships
    SET visits_count = visits_count + 1, last_visit_at = now(), updated_at = now()
    WHERE id = v_m.id;

  IF (SELECT count(*) FROM public.loyalty_ledger WHERE membership_id = v_m.id AND reason = 'purchase') >= 5 THEN
    INSERT INTO public.loyalty_user_badges (user_id, badge_slug, store_id)
      VALUES (v_tok.user_id, 'cliente-fiel', v_store_id) ON CONFLICT DO NOTHING;
  END IF;
  INSERT INTO public.loyalty_user_badges (user_id, badge_slug)
    VALUES (v_tok.user_id, 'primeiro-ponto') ON CONFLICT DO NOTHING;

  SELECT * INTO v_m FROM public.loyalty_memberships WHERE id = v_m.id;
  RETURN jsonb_build_object(
    'ok', true,
    'points_awarded', COALESCE((SELECT points FROM public.loyalty_ledger WHERE id = v_ledger), 0),
    'cashback_cents', v_cash,
    'credit_used_cents', v_use,
    'customer', (SELECT COALESCE(NULLIF(nickname, ''), full_name, 'Cliente') FROM public.profiles WHERE id = v_tok.user_id),
    'balance', v_m.points_balance,
    'credit_cents', v_m.credit_cents,
    'tier', (SELECT name FROM public.loyalty_tiers WHERE id = v_m.tier_id)
  );
END $function$;

-- SEO overrides: no public table read; pages fetch one entity through a narrow lookup.
CREATE OR REPLACE FUNCTION public.seo_overrides_for(p_type text, p_key text)
RETURNS TABLE(city text, title text, description text, keywords text[], image_url text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT o.city, o.title, o.description, o.keywords, o.image_url
  FROM public.seo_overrides o
  WHERE o.entity_type = p_type AND o.entity_key = p_key
$$;
REVOKE EXECUTE ON FUNCTION public.seo_overrides_for(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.seo_overrides_for(text, text) TO anon, authenticated, service_role;

DROP POLICY IF EXISTS "SEO public read" ON public.seo_overrides;
CREATE POLICY "SEO admin read" ON public.seo_overrides
  FOR SELECT TO authenticated
  USING ((select public.has_role((select auth.uid()), 'admin'::app_role)));
REVOKE SELECT ON public.seo_overrides FROM anon;
REVOKE SELECT (id, entity_type, entity_key, city, title, description, keywords, image_url, created_at, updated_at) ON public.seo_overrides FROM anon;
