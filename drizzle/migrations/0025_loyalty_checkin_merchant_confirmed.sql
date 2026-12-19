-- Self-service check-in trusted caller-supplied coordinates; it no longer awards anything.
CREATE OR REPLACE FUNCTION public.loyalty_checkin(p_store_id uuid, p_lat double precision, p_lng double precision)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'auth_required'); END IF;
  RETURN jsonb_build_object('ok', false, 'error', 'qr_required');
END $function$;
REVOKE EXECUTE ON FUNCTION public.loyalty_checkin(uuid, double precision, double precision) FROM PUBLIC, anon;

-- Check-in is confirmed by the store owner from the customer's one-time QR code.
CREATE OR REPLACE FUNCTION public.loyalty_confirm_checkin(p_code text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_store_id uuid;
  v_tok public.loyalty_checkin_tokens;
  v_pts int;
  v_id uuid;
  v_m public.loyalty_memberships;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'auth_required'); END IF;
  SELECT id INTO v_store_id FROM public.stores WHERE owner_id = v_uid ORDER BY created_at LIMIT 1;
  IF v_store_id IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'no_store'); END IF;
  IF NOT EXISTS (SELECT 1 FROM public.loyalty_programs WHERE store_id = v_store_id AND active) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'program_inactive');
  END IF;

  SELECT * INTO v_tok FROM public.loyalty_checkin_tokens
    WHERE code = upper(trim(p_code)) AND used_at IS NULL AND expires_at > now() FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'invalid_code'); END IF;
  IF v_tok.user_id = v_uid THEN RETURN jsonb_build_object('ok', false, 'error', 'invalid_code'); END IF;

  UPDATE public.loyalty_checkin_tokens SET used_at = now(), used_by_store = v_store_id WHERE id = v_tok.id;

  v_pts := public.loyalty_reason_points(v_store_id, 'checkin');
  v_id := public.loyalty_award(v_tok.user_id, v_store_id, 'checkin', v_pts, 'store', v_store_id,
    'checkin:' || v_store_id || ':' || v_tok.user_id || ':' ||
      to_char(now() AT TIME ZONE 'America/Sao_Paulo', 'YYYYMMDD'));
  IF v_id IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'already_today'); END IF;

  SELECT * INTO v_m FROM public.loyalty_memberships WHERE store_id = v_store_id AND user_id = v_tok.user_id;
  UPDATE public.loyalty_memberships
    SET visits_count = visits_count + 1, last_visit_at = now(), updated_at = now()
    WHERE id = v_m.id;

  RETURN jsonb_build_object(
    'ok', true,
    'points', COALESCE((SELECT points FROM public.loyalty_ledger WHERE id = v_id), 0),
    'customer', (SELECT COALESCE(NULLIF(nickname, ''), full_name, 'Cliente') FROM public.profiles WHERE id = v_tok.user_id),
    'balance', (SELECT points_balance FROM public.loyalty_memberships WHERE id = v_m.id)
  );
END $function$;
REVOKE EXECUTE ON FUNCTION public.loyalty_confirm_checkin(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.loyalty_confirm_checkin(text) TO authenticated, service_role;