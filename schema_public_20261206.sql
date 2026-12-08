--
-- PostgreSQL database dump
--

\restrict YHmjXn7rUA6G3tiu3uy9qZ5WbFS6jwYt07CZDRlCmXwO93PNXJOpVbQiWlrc3SM

-- Dumped from database version 17.11
-- Dumped by pg_dump version 17.12

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: admin_add_points(uuid, text, integer, uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_add_points(p_user_id uuid, p_reason text, p_points integer, p_idempotency_key uuid, p_package_id uuid DEFAULT NULL::uuid, p_notes text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
    SELECT public.apply_wallet_transaction(
        p_user_id,
        'ADD',
        p_reason,
        p_points,
        p_idempotency_key,
        p_package_id,
        p_notes
    );
$$;


--
-- Name: admin_add_points_v2(uuid, integer, uuid, uuid, text, numeric, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_add_points_v2(p_user_id uuid, p_points integer, p_idempotency_key uuid, p_package_id uuid DEFAULT NULL::uuid, p_notes text DEFAULT NULL::text, p_received_amount numeric DEFAULT NULL::numeric, p_received_currency text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  c_manual_limit constant integer := 200;
  v_actor uuid := auth.uid();
  v_notes text := nullif(btrim(p_notes), '');
  v_currency text := nullif(btrim(p_received_currency), '');
  v_reason text;
  v_profile record;
  v_wallet record;
  v_pk_name text;
  v_pk_points integer;
  v_pk_price numeric;
  v_pk_currency text;
  v_existing record;
  v_balance_after integer;
  v_payload jsonb;
  v_tx uuid;
begin
  if v_actor is null or not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_user_id is null or p_idempotency_key is null or p_points is null or p_points <= 0 then
    raise exception 'INVALID_INPUT';
  end if;
  if v_notes is not null and char_length(v_notes) > 1000 then raise exception 'NOTES_TOO_LONG'; end if;

  -- received amount: both fields or neither; SYP whole numbers only
  if (p_received_amount is null) <> (v_currency is null) then raise exception 'INVALID_AMOUNT'; end if;
  if p_received_amount is not null then
    if v_currency <> 'SYP'
       or p_received_amount <= 0
       or p_received_amount >= 1000000000000
       or p_received_amount <> trunc(p_received_amount) then
      raise exception 'INVALID_AMOUNT';
    end if;
  end if;

  -- mode
  if p_package_id is null then
    v_reason := 'MANUAL_RECHARGE';
    if p_points > c_manual_limit then raise exception 'POINTS_LIMIT_EXCEEDED'; end if;
    if v_notes is null then raise exception 'NOTES_REQUIRED'; end if;
    if p_received_amount is null then raise exception 'AMOUNT_REQUIRED'; end if;
  else
    v_reason := 'PACKAGE_RECHARGE';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_idempotency_key::text, 0));

  v_payload := pg_catalog.jsonb_build_object(
    'user_id', p_user_id,
    'transaction_type', 'ADD',
    'reason', v_reason,
    'points', p_points,
    'package_id', p_package_id,
    'notes', v_notes,
    'received_amount', p_received_amount,
    'received_currency', v_currency);

  select * into v_existing from public.point_transactions where idempotency_key = p_idempotency_key;
  if found then
    if v_existing.request_payload <> v_payload then raise exception 'IDEMPOTENCY_KEY_REUSED'; end if;
    return pg_catalog.jsonb_build_object(
      'success', true, 'replayed', true,
      'transaction_id', v_existing.id,
      'balance_before', v_existing.balance_before,
      'balance_after', v_existing.balance_after,
      'points_delta', v_existing.points_delta,
      'reason', v_existing.reason,
      'received_amount', v_existing.received_amount,
      'received_currency', v_existing.received_currency);
  end if;

  select id, username, display_name, role into v_profile
  from public.profiles where id = p_user_id for update;
  if not found or v_profile.role <> 'student' then raise exception 'STUDENT_NOT_FOUND'; end if;

  insert into public.wallets (user_id, balance) values (p_user_id, 0)
  on conflict (user_id) do nothing;
  select * into v_wallet from public.wallets where user_id = p_user_id for update;

  if p_package_id is not null then
    select pp.name, pp.points, pp.price, pp.currency
      into v_pk_name, v_pk_points, v_pk_price, v_pk_currency
    from public.point_packages pp
    where pp.id = p_package_id and pp.is_active = true for share;
    if not found then raise exception 'PACKAGE_NOT_AVAILABLE'; end if;
    if v_pk_points <> p_points then raise exception 'PACKAGE_POINTS_MISMATCH'; end if;
  end if;

  v_balance_after := v_wallet.balance + p_points;

  update public.wallets set balance = v_balance_after, updated_at = now()
  where user_id = p_user_id;

  insert into public.point_transactions (
    user_id, username_snapshot, display_name_snapshot, transaction_type, reason,
    points_delta, balance_before, balance_after,
    package_id, package_name_snapshot, package_points_snapshot, package_price_snapshot, currency_snapshot,
    notes, created_by, idempotency_key, request_payload, received_amount, received_currency)
  values (
    p_user_id, v_profile.username, v_profile.display_name, 'ADD', v_reason,
    p_points, v_wallet.balance, v_balance_after,
    p_package_id,
    v_pk_name, v_pk_points, v_pk_price, v_pk_currency,
    v_notes, v_actor, p_idempotency_key, v_payload, p_received_amount, v_currency)
  returning id into v_tx;

  return pg_catalog.jsonb_build_object(
    'success', true, 'replayed', false,
    'transaction_id', v_tx,
    'balance_before', v_wallet.balance,
    'balance_after', v_balance_after,
    'points_delta', p_points,
    'reason', v_reason,
    'received_amount', p_received_amount,
    'received_currency', v_currency);
end $$;


--
-- Name: admin_check_wallet_integrity(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_check_wallet_integrity() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_result jsonb;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  -- expected balance = balance_after of the newest transaction, or 0 when the wallet has none
  with w as (
    select
      wl.user_id,
      wl.balance,
      coalesce((
        select pt.balance_after
        from public.point_transactions pt
        where pt.user_id = wl.user_id
        order by pt.created_at desc, pt.id desc
        limit 1
      ), 0) as expected
    from public.wallets wl
  ),
  bad as (
    select w.user_id, w.balance, w.expected, p.username, p.is_test
    from w
    left join public.profiles p on p.id = w.user_id
    where w.balance <> w.expected
  )
  select pg_catalog.jsonb_build_object(
    'checked_at', now(),
    'wallets_checked', (select count(*) from w),
    'mismatch_count', (select count(*) from bad),
    'mismatches', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'user_id', b.user_id,
          'username', b.username,
          'is_test', b.is_test,
          'balance', b.balance,
          'expected_balance', b.expected,
          'difference', b.balance - b.expected)
        order by abs(b.balance - b.expected) desc, b.user_id)
      from (select * from bad order by abs(balance - expected) desc limit 200) b
    ), '[]'::jsonb)
  )
  into v_result;
  return v_result;
end;
$$;


--
-- Name: admin_create_point_package(text, integer, numeric, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_create_point_package(p_name text, p_points integer, p_price numeric, p_currency text, p_order_index integer DEFAULT 0) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_package public.point_packages%rowtype;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  -- SYP is the only allowed currency
  if p_name is null
     or pg_catalog.btrim(p_name) = ''
     or pg_catalog.char_length(pg_catalog.btrim(p_name)) > 100
     or p_points is null
     or p_points <= 0
     or p_price is null
     or p_price < 0
     or p_price = 'NaN'::numeric
     or p_currency is null
     or p_currency <> 'SYP' then
    raise exception 'INVALID_PACKAGE_INPUT';
  end if;
  insert into public.point_packages (name, points, price, currency, order_index, is_active)
  values (pg_catalog.btrim(p_name), p_points, p_price, p_currency, coalesce(p_order_index, 0), true)
  returning * into v_package;
  return pg_catalog.to_jsonb(v_package);
end;
$$;


--
-- Name: admin_deduct_points(uuid, text, integer, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_deduct_points(p_user_id uuid, p_reason text, p_points integer, p_idempotency_key uuid, p_notes text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_actor uuid;
  v_role text;
  v_username text;
  v_display text;
  v_balance integer;
  v_after integer;
  v_notes text;
  v_payload jsonb;
  v_tx uuid;
  v_ex_id uuid;
  v_ex_before integer;
  v_ex_after integer;
  v_ex_delta integer;
  v_ex_payload jsonb;
begin
  v_actor := auth.uid();
  if v_actor is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  if p_user_id is null or p_idempotency_key is null or p_points is null or p_points <= 0 then
    raise exception 'INVALID_INPUT';
  end if;
  if p_reason is null or p_reason <> 'MISTAKEN_POINTS_REVERSAL' then
    raise exception 'INVALID_DEDUCT_REASON';
  end if;
  if p_notes is not null and pg_catalog.char_length(p_notes) > 1000 then
    raise exception 'NOTES_TOO_LONG';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_idempotency_key::text, 0));
  v_notes := nullif(pg_catalog.btrim(p_notes), '');
  v_payload := pg_catalog.jsonb_build_object('user_id', p_user_id, 'transaction_type', 'DEDUCT', 'reason', p_reason, 'points', p_points, 'package_id', null::uuid, 'notes', v_notes);
  select id, request_payload, balance_before, balance_after, points_delta
    into v_ex_id, v_ex_payload, v_ex_before, v_ex_after, v_ex_delta
    from public.point_transactions
    where idempotency_key = p_idempotency_key;
  if found then
    if v_ex_payload <> v_payload then
      raise exception 'IDEMPOTENCY_KEY_REUSED';
    end if;
    return pg_catalog.jsonb_build_object('success', true, 'replayed', true, 'transaction_id', v_ex_id, 'balance_before', v_ex_before, 'balance_after', v_ex_after, 'points_delta', v_ex_delta);
  end if;
  select username, display_name, role
    into v_username, v_display, v_role
    from public.profiles
    where id = p_user_id
    for update;
  if not found or v_role <> 'student' then
    raise exception 'STUDENT_NOT_FOUND';
  end if;
  insert into public.wallets (user_id, balance) values (p_user_id, 0) on conflict (user_id) do nothing;
  select balance into v_balance from public.wallets where user_id = p_user_id for update;
  v_after := v_balance - p_points;
  if v_after < 0 then
    raise exception 'INSUFFICIENT_POINTS';
  end if;
  update public.wallets set balance = v_after, updated_at = now() where user_id = p_user_id;
  insert into public.point_transactions (user_id, username_snapshot, display_name_snapshot, transaction_type, reason, points_delta, balance_before, balance_after, notes, created_by, idempotency_key, request_payload)
  values (p_user_id, v_username, v_display, 'DEDUCT', p_reason, -p_points, v_balance, v_after, v_notes, v_actor, p_idempotency_key, v_payload)
  returning id into v_tx;
  return pg_catalog.jsonb_build_object('success', true, 'replayed', false, 'transaction_id', v_tx, 'balance_before', v_balance, 'balance_after', v_after, 'points_delta', -p_points);
end $$;


--
-- Name: admin_delete_content(text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_delete_content(p_kind text, p_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_paths jsonb := '[]'::jsonb;
  v_found boolean := false;
  v_subject text;
  v_title text;
begin
  if not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  if p_id is null or p_kind is null or p_kind not in ('unit','chapter','lesson','pdf','question_file') then
    raise exception 'INVALID_INPUT';
  end if;
  if p_kind = 'unit' then
    -- remember what is being deleted for the audit entry
    select u.subject_id, u.title into v_subject, v_title from public.course_units u where u.id = p_id;
    select coalesce(jsonb_agg(p.file_path order by p.file_path), '[]'::jsonb) into v_paths
    from public.lesson_pdfs p
    join public.course_lessons l on l.id = p.lesson_id and l.subject_id = p.subject_id
    where l.unit_id = p_id;
    delete from public.course_units where id = p_id;
    v_found := found;
  elsif p_kind = 'chapter' then
    select c.subject_id, c.title into v_subject, v_title from public.course_chapters c where c.id = p_id;
    select coalesce(jsonb_agg(p.file_path order by p.file_path), '[]'::jsonb) into v_paths
    from public.lesson_pdfs p
    join public.course_lessons l on l.id = p.lesson_id and l.subject_id = p.subject_id
    where l.chapter_id = p_id;
    delete from public.course_chapters where id = p_id;
    v_found := found;
  elsif p_kind = 'lesson' then
    select l.subject_id, l.title into v_subject, v_title from public.course_lessons l where l.id = p_id;
    select coalesce(jsonb_agg(p.file_path order by p.file_path), '[]'::jsonb) into v_paths
    from public.lesson_pdfs p
    where p.lesson_id = p_id;
    delete from public.course_lessons where id = p_id;
    v_found := found;
  elsif p_kind = 'question_file' then
    select q.subject_id, q.title into v_subject, v_title from public.question_files q where q.id = p_id;
    select coalesce(jsonb_agg(q.file_path), '[]'::jsonb) into v_paths
    from public.question_files q
    where q.id = p_id;
    delete from public.question_files where id = p_id;
    v_found := found;
  else
    select p.subject_id, p.title into v_subject, v_title from public.lesson_pdfs p where p.id = p_id;
    select coalesce(jsonb_agg(p.file_path), '[]'::jsonb) into v_paths
    from public.lesson_pdfs p
    where p.id = p_id;
    delete from public.lesson_pdfs where id = p_id;
    v_found := found;
  end if;
  if not v_found then
    raise exception 'NOT_FOUND';
  end if;
  -- audit entry (same transaction as the delete)
  perform public.log_admin_event(
    'CONTENT_DELETE', null, v_subject, null,
    jsonb_build_object('kind', p_kind, 'id', p_id, 'title', v_title, 'file_count', jsonb_array_length(v_paths)));
  return jsonb_build_object('success', true, 'kind', p_kind, 'id', p_id, 'file_paths', v_paths);
end;
$$;


--
-- Name: admin_delete_point_package(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_delete_point_package(p_package_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    v_deleted_id UUID;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'ADMIN_ONLY';
    END IF;

    IF p_package_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_PACKAGE_ID';
    END IF;

    DELETE FROM public.point_packages
    WHERE id = p_package_id
    RETURNING id INTO v_deleted_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'PACKAGE_NOT_FOUND';
    END IF;

    RETURN pg_catalog.jsonb_build_object(
        'success', TRUE,
        'deleted_package_id', v_deleted_id
    );

EXCEPTION
    WHEN foreign_key_violation THEN
        RAISE EXCEPTION 'PACKAGE_IN_USE';
END;
$$;


--
-- Name: admin_get_audit_event_types(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_audit_event_types() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  return coalesce(
    (select pg_catalog.jsonb_agg(t.event_type order by t.event_type)
     from (select distinct a.event_type from public.admin_audit_log a) t),
    '[]'::jsonb);
end;
$$;


--
-- Name: admin_get_audit_log(text, uuid, uuid, date, date, text, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_audit_log(p_event_type text DEFAULT NULL::text, p_admin_id uuid DEFAULT NULL::uuid, p_target_user_id uuid DEFAULT NULL::uuid, p_date_from date DEFAULT NULL::date, p_date_to date DEFAULT NULL::date, p_timezone text DEFAULT NULL::text, p_limit integer DEFAULT 50, p_offset integer DEFAULT 0) RETURNS TABLE(events jsonb, total_count bigint)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_event text := nullif(pg_catalog.btrim(p_event_type), '');
  v_timezone text;
  v_from_ts timestamptz;
  v_to_ts timestamptz;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  if v_event is not null and char_length(v_event) > 64 then
    raise exception 'INVALID_EVENT_TYPE';
  end if;
  if p_date_from is not null and p_date_to is not null and p_date_from > p_date_to then
    raise exception 'INVALID_DATE_RANGE';
  end if;
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'INVALID_PAGE_LIMIT';
  end if;
  if p_offset is null or p_offset < 0 then
    raise exception 'INVALID_PAGE_OFFSET';
  end if;
  v_timezone := coalesce(nullif(pg_catalog.btrim(p_timezone), ''), 'Asia/Damascus');
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = v_timezone) then
    raise exception 'INVALID_TIMEZONE';
  end if;
  if p_date_from is not null then
    v_from_ts := p_date_from::timestamp at time zone v_timezone;
  end if;
  if p_date_to is not null then
    v_to_ts := (p_date_to + 1)::timestamp at time zone v_timezone;
  end if;
  return query
  with filtered as (
    select a.*
    from public.admin_audit_log as a
    where (v_event is null or a.event_type = v_event)
      and (p_admin_id is null or a.admin_id = p_admin_id)
      and (p_target_user_id is null or a.target_user_id = p_target_user_id)
      and (v_from_ts is null or a.created_at >= v_from_ts)
      and (v_to_ts is null or a.created_at < v_to_ts)
  ),
  counted as (
    select count(*) as total from filtered
  ),
  page as (
    select * from filtered
    order by created_at desc, id desc
    limit p_limit offset p_offset
  )
  select
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id', p.id,
          'created_at', p.created_at,
          'event_type', p.event_type,
          'admin_id', p.admin_id,
          'admin_username', p.admin_username_snapshot,
          'target_user_id', p.target_user_id,
          'target_username', tp.username,
          'target_subject_id', p.target_subject_id,
          'term_id', p.term_id,
          'details', p.details
        )
        order by p.created_at desc, p.id desc
      ),
      '[]'::jsonb
    ) as events,
    (select total from counted) as total_count
  from page p
  left join public.profiles tp on tp.id = p.target_user_id;
end;
$$;


--
-- Name: admin_get_point_transactions(uuid, text, text, date, date, text, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_point_transactions(p_user_id uuid DEFAULT NULL::uuid, p_transaction_type text DEFAULT NULL::text, p_reason text DEFAULT NULL::text, p_date_from date DEFAULT NULL::date, p_date_to date DEFAULT NULL::date, p_timezone text DEFAULT 'Asia/Damascus'::text, p_limit integer DEFAULT 50, p_offset integer DEFAULT 0) RETURNS TABLE(transactions jsonb, total_count bigint)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    v_timezone TEXT;
    v_from_ts  TIMESTAMPTZ;
    v_to_ts    TIMESTAMPTZ;
BEGIN
    -- 1. التحقق من صلاحيات المدير
    IF auth.uid() IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'ADMIN_ONLY';
    END IF;

    -- 2. التحقق من نطاق التواريخ
    IF p_date_from IS NOT NULL
       AND p_date_to IS NOT NULL
       AND p_date_from > p_date_to THEN
        RAISE EXCEPTION 'INVALID_DATE_RANGE';
    END IF;

    -- 3. التحقق من نوع العملية
    IF p_transaction_type IS NOT NULL
       AND p_transaction_type NOT IN ('ADD', 'DEDUCT') THEN
        RAISE EXCEPTION 'INVALID_TRANSACTION_TYPE';
    END IF;

    -- 4. التحقق من سبب العملية
    IF p_reason IS NOT NULL
       AND p_reason NOT IN (
           'PACKAGE_RECHARGE',
           'SUBJECT_PURCHASE',
           'MISTAKEN_POINTS_REVERSAL',
           'REFUND'
       ) THEN
        RAISE EXCEPTION 'INVALID_TRANSACTION_REASON';
    END IF;

    -- 5. التحقق من إعدادات التصفح (Pagination)
    IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
        RAISE EXCEPTION 'INVALID_PAGE_LIMIT';
    END IF;

    IF p_offset IS NULL OR p_offset < 0 THEN
        RAISE EXCEPTION 'INVALID_PAGE_OFFSET';
    END IF;

    -- 6. التحقق من المنطقة الزمنية
    v_timezone := COALESCE(
        NULLIF(pg_catalog.btrim(p_timezone), ''),
        'Asia/Damascus'
    );

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_timezone_names
        WHERE name = v_timezone
    ) THEN
        RAISE EXCEPTION 'INVALID_TIMEZONE';
    END IF;

    -- 7. تحويل حدود التاريخ إلى توقيت UTC فعلي
    IF p_date_from IS NOT NULL THEN
        v_from_ts := p_date_from::TIMESTAMP AT TIME ZONE v_timezone;
    END IF;

    IF p_date_to IS NOT NULL THEN
        v_to_ts := (p_date_to + 1)::TIMESTAMP AT TIME ZONE v_timezone;
    END IF;

    -- 8. جلب النتائج والإجمالي
    RETURN QUERY
    WITH filtered AS (
        SELECT pt.*
        FROM public.point_transactions AS pt
        WHERE
            (p_user_id IS NULL OR pt.user_id = p_user_id)
            AND (
                p_transaction_type IS NULL
                OR pt.transaction_type = p_transaction_type
            )
            AND (
                p_reason IS NULL
                OR pt.reason = p_reason
            )
            AND (
                v_from_ts IS NULL
                OR pt.created_at >= v_from_ts
            )
            AND (
                v_to_ts IS NULL
                OR pt.created_at < v_to_ts
            )
    ),
    counted AS (
        SELECT COUNT(*) AS total FROM filtered
    ),
    page AS (
        SELECT *
        FROM filtered
        ORDER BY created_at DESC, id DESC
        LIMIT p_limit
        OFFSET p_offset
    )
    SELECT
    COALESCE(
        pg_catalog.jsonb_agg(
            pg_catalog.jsonb_build_object(
                'id', p.id,
                'user_id', p.user_id,
                'username_snapshot', p.username_snapshot,
                'display_name_snapshot', p.display_name_snapshot,
                'transaction_type', p.transaction_type,
                'reason', p.reason,
                'points_delta', p.points_delta,
                'balance_before', p.balance_before,
                'balance_after', p.balance_after,
                'package_id', p.package_id,
                'package_name_snapshot', p.package_name_snapshot,
                'package_points_snapshot', p.package_points_snapshot,
                'package_price_snapshot', p.package_price_snapshot,
                'currency_snapshot', p.currency_snapshot,
                'notes', p.notes,
                'created_by', p.created_by,
                'created_at', p.created_at
            )
            ORDER BY p.created_at DESC, p.id DESC
        ),
        '[]'::JSONB
    ) AS transactions,
    (SELECT total FROM counted) AS total_count
FROM page p;
END;
$$;


--
-- Name: admin_get_point_transactions_v2(uuid, text, text, date, date, text, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_point_transactions_v2(p_user_id uuid DEFAULT NULL::uuid, p_transaction_type text DEFAULT NULL::text, p_reason text DEFAULT NULL::text, p_date_from date DEFAULT NULL::date, p_date_to date DEFAULT NULL::date, p_timezone text DEFAULT NULL::text, p_limit integer DEFAULT 50, p_offset integer DEFAULT 0) RETURNS TABLE(transactions jsonb, total_count bigint)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_timezone text;
  v_from_ts timestamptz;
  v_to_ts timestamptz;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  if p_date_from is not null and p_date_to is not null and p_date_from > p_date_to then
    raise exception 'INVALID_DATE_RANGE';
  end if;
  if p_transaction_type is not null and p_transaction_type not in ('ADD', 'DEDUCT') then
    raise exception 'INVALID_TRANSACTION_TYPE';
  end if;
  -- v2: MANUAL_RECHARGE is now an accepted reason filter
  if p_reason is not null and p_reason not in (
       'PACKAGE_RECHARGE', 'MANUAL_RECHARGE', 'SUBJECT_PURCHASE',
       'MISTAKEN_POINTS_REVERSAL', 'REFUND') then
    raise exception 'INVALID_TRANSACTION_REASON';
  end if;
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'INVALID_PAGE_LIMIT';
  end if;
  if p_offset is null or p_offset < 0 then
    raise exception 'INVALID_PAGE_OFFSET';
  end if;
  v_timezone := coalesce(nullif(pg_catalog.btrim(p_timezone), ''), 'Asia/Damascus');
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = v_timezone) then
    raise exception 'INVALID_TIMEZONE';
  end if;
  -- local day boundaries converted to real UTC instants
  if p_date_from is not null then
    v_from_ts := p_date_from::timestamp at time zone v_timezone;
  end if;
  if p_date_to is not null then
    v_to_ts := (p_date_to + 1)::timestamp at time zone v_timezone;
  end if;
  return query
  with filtered as (
    select pt.*
    from public.point_transactions as pt
    where (p_user_id is null or pt.user_id = p_user_id)
      and (p_transaction_type is null or pt.transaction_type = p_transaction_type)
      and (p_reason is null or pt.reason = p_reason)
      and (v_from_ts is null or pt.created_at >= v_from_ts)
      and (v_to_ts is null or pt.created_at < v_to_ts)
  ),
  counted as (
    select count(*) as total from filtered
  ),
  page as (
    select * from filtered
    order by created_at desc, id desc
    limit p_limit offset p_offset
  )
  select
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id', p.id,
          'user_id', p.user_id,
          'username_snapshot', p.username_snapshot,
          'display_name_snapshot', p.display_name_snapshot,
          'transaction_type', p.transaction_type,
          'reason', p.reason,
          'points_delta', p.points_delta,
          'balance_before', p.balance_before,
          'balance_after', p.balance_after,
          'package_id', p.package_id,
          'package_name_snapshot', p.package_name_snapshot,
          'package_points_snapshot', p.package_points_snapshot,
          'package_price_snapshot', p.package_price_snapshot,
          'currency_snapshot', p.currency_snapshot,
          'notes', p.notes,
          'created_by', p.created_by,
          'created_at', p.created_at,
          'received_amount', p.received_amount,
          'received_currency', p.received_currency,
          'related_transaction_id', p.related_transaction_id
        )
        order by p.created_at desc, p.id desc
      ),
      '[]'::jsonb
    ) as transactions,
    (select total from counted) as total_count
  from page p;
end;
$$;


--
-- Name: admin_get_storage_report(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_storage_report() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  c_bucket constant text := 'subject-files';
  v_result jsonb;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  -- folder placeholders created by the dashboard are ignored
  with objs as (
    select o.name, o.created_at, nullif(o.metadata ->> 'size', '')::bigint as size_bytes
    from storage.objects o
    where o.bucket_id = c_bucket
      and o.name not like '%.emptyFolderPlaceholder'
  ),
  orphan as (
    select * from objs
    where not exists (select 1 from public.lesson_pdfs p where p.file_path = objs.name)
  ),
  missing as (
    select p.id, p.file_path, p.title
    from public.lesson_pdfs p
    where not exists (select 1 from objs where objs.name = p.file_path)
  )
  select pg_catalog.jsonb_build_object(
    'bucket', c_bucket,
    'storage_file_count', (select count(*) from objs),
    'storage_total_bytes', coalesce((select sum(size_bytes) from objs), 0),
    'referenced_count', (select count(*) from public.lesson_pdfs),
    'orphan_count', (select count(*) from orphan),
    'orphan_bytes', coalesce((select sum(size_bytes) from orphan), 0),
    'orphans', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'path', o.name, 'size_bytes', o.size_bytes, 'created_at', o.created_at)
        order by o.created_at desc)
      from (select * from orphan order by created_at desc limit 200) o
    ), '[]'::jsonb),
    'missing_count', (select count(*) from missing),
    'missing', coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object('lesson_pdf_id', m.id, 'path', m.file_path, 'title', m.title)
        order by m.file_path)
      from (select * from missing order by file_path limit 200) m
    ), '[]'::jsonb)
  )
  into v_result;
  return v_result;
end;
$$;


--
-- Name: admin_get_student_profile(uuid, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_student_profile(p_user_id uuid, p_tx_limit integer DEFAULT 50, p_tx_offset integer DEFAULT 0) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_p record;
  v_email text;
  v_balance integer;
  v_term_id uuid;
  v_totals jsonb;
  v_counts jsonb;
  v_purchases jsonb;
  v_dev jsonb;
  v_tx jsonb;
  v_tx_total bigint;
begin
  if auth.uid() is null or not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_user_id is null then raise exception 'INVALID_INPUT'; end if;
  if p_tx_limit is null or p_tx_limit < 1 or p_tx_limit > 200 then raise exception 'INVALID_PAGE_LIMIT'; end if;
  if p_tx_offset is null or p_tx_offset < 0 then raise exception 'INVALID_PAGE_OFFSET'; end if;

  select pr.id, pr.username, pr.academic_year, pr.created_at, pr.last_seen_at,
         pr.is_disabled, pr.disabled_reason, pr.is_test
  into v_p
  from public.profiles pr
  where pr.id = p_user_id and pr.role = 'student' and pr.deleted_at is null;
  if not found then raise exception 'USER_NOT_FOUND'; end if;

  select u.email into v_email from auth.users u where u.id = p_user_id;
  select w.balance into v_balance from public.wallets w where w.user_id = p_user_id;
  v_balance := coalesce(v_balance, 0);

  select t.id into v_term_id
  from public.terms t
  where t.starts_at <= now() and t.ends_at > now()
  order by t.starts_at desc limit 1;

  select jsonb_build_object(
    'total_recharged', coalesce(sum(pt.points_delta) filter (where pt.reason in ('PACKAGE_RECHARGE', 'MANUAL_RECHARGE')), 0),
    'total_spent',     coalesce(-sum(pt.points_delta) filter (where pt.reason = 'SUBJECT_PURCHASE'), 0),
    'total_refunded',  coalesce(sum(pt.points_delta) filter (where pt.reason = 'REFUND'), 0),
    'total_reversed',  coalesce(-sum(pt.points_delta) filter (where pt.reason = 'MISTAKEN_POINTS_REVERSAL'), 0)
  ) into v_totals
  from public.point_transactions pt where pt.user_id = p_user_id;

  select jsonb_build_object(
    'current_term_count',   count(*) filter (where sp.term_id = v_term_id and sp.revoked_at is null),
    'total_purchase_count', count(*) filter (where sp.source = 'purchase'),
    'granted_count',        count(*) filter (where sp.source = 'admin_grant'),
    'revoked_count',        count(*) filter (where sp.revoked_at is not null)
  ) into v_counts
  from public.subject_purchases sp where sp.user_id = p_user_id;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', x.id,
           'subject_id', x.subject_id,
           'subject_name', x.subject_name_snapshot,
           'term_id', x.term_id,
           'term_name', x.term_name,
           'source', x.source,
           'original_price', x.original_price,
           'discount_percent', x.discount_percent,
           'price_paid', x.price_paid,
           'grant_reason', x.grant_reason,
           'purchased_at', x.purchased_at,
           'revoked_at', x.revoked_at,
           'is_revoked', (x.revoked_at is not null),
           'is_current_term', (coalesce(x.term_id = v_term_id, false) and x.revoked_at is null)
         ) order by x.purchased_at desc, x.id desc), '[]'::jsonb)
  into v_purchases
  from (
    select sp.*, t.name as term_name
    from public.subject_purchases sp
    join public.terms t on t.id = sp.term_id
    where sp.user_id = p_user_id
    order by sp.purchased_at desc, sp.id desc
    limit 100
  ) x;

  select jsonb_build_object(
    'device_model', d.device_model, 'bound_at', d.bound_at,
    'last_transfer_at', d.last_transfer_at, 'transfer_count', d.transfer_count
  ) into v_dev
  from public.user_devices d where d.user_id = p_user_id;

  select count(*) into v_tx_total from public.point_transactions pt where pt.user_id = p_user_id;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', x.id,
           'transaction_type', x.transaction_type,
           'reason', x.reason,
           'points_delta', x.points_delta,
           'balance_before', x.balance_before,
           'balance_after', x.balance_after,
           'package_name_snapshot', x.package_name_snapshot,
           'package_price_snapshot', x.package_price_snapshot,
           'currency_snapshot', x.currency_snapshot,
           'notes', x.notes,
           'created_by', x.created_by,
           'created_at', x.created_at,
           'related_transaction_id', x.related_transaction_id,
           'is_refunded', x.is_refunded,
           'is_refundable', (x.transaction_type = 'DEDUCT'
                             and x.reason in ('SUBJECT_PURCHASE', 'MISTAKEN_POINTS_REVERSAL')
                             and not x.is_refunded),
           'subject_id', x.subj_id,
           'subject_name', x.subj_name,
           'purchase_id', x.purchase_id,
           'purchase_revoked', x.purchase_revoked,
           'received_amount', x.received_amount,
           'received_currency', x.received_currency
         ) order by x.created_at desc, x.id desc), '[]'::jsonb)
  into v_tx
  from (
    select pt.*,
           exists (select 1 from public.point_transactions r
                   where r.reason = 'REFUND' and r.related_transaction_id = pt.id) as is_refunded,
           coalesce(sp.subject_id, spr.subject_id) as subj_id,
           coalesce(sp.subject_name_snapshot, spr.subject_name_snapshot) as subj_name,
           coalesce(sp.id, spr.id) as purchase_id,
           (coalesce(sp.revoked_at, spr.revoked_at) is not null) as purchase_revoked
    from public.point_transactions pt
    left join public.subject_purchases sp on sp.point_transaction_id = pt.id
    left join public.subject_purchases spr on spr.refund_transaction_id = pt.id
    where pt.user_id = p_user_id
    order by pt.created_at desc, pt.id desc
    limit p_tx_limit offset p_tx_offset
  ) x;

  return jsonb_build_object(
    'profile', jsonb_build_object(
      'id', v_p.id, 'username', v_p.username, 'email', v_email,
      'academic_year', v_p.academic_year, 'created_at', v_p.created_at,
      'last_seen_at', v_p.last_seen_at, 'is_disabled', v_p.is_disabled,
      'disabled_reason', v_p.disabled_reason, 'is_test', v_p.is_test),
    'balance', v_balance,
    'totals', v_totals,
    'subjects_summary', v_counts,
    'current_term_id', v_term_id,
    'purchases', v_purchases,
    'device', v_dev,
    'transactions', v_tx,
    'transactions_total', v_tx_total
  );
end $$;


--
-- Name: admin_get_wallet_statistics(date, date, uuid, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_wallet_statistics(p_date_from date DEFAULT NULL::date, p_date_to date DEFAULT NULL::date, p_user_id uuid DEFAULT NULL::uuid, p_transaction_type text DEFAULT NULL::text, p_reason text DEFAULT NULL::text, p_timezone text DEFAULT 'Asia/Damascus'::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    v_result JSONB;
    v_from_ts TIMESTAMPTZ;
    v_to_ts TIMESTAMPTZ;
    v_timezone TEXT;
BEGIN
    -- 1. التحقق من صلاحية المشرف
    IF auth.uid() IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'ADMIN_ONLY';
    END IF;

    -- 2. التحقق من صحة الفترة الزمنية
    IF p_date_from IS NOT NULL
       AND p_date_to IS NOT NULL
       AND p_date_from > p_date_to THEN
        RAISE EXCEPTION 'INVALID_DATE_RANGE';
    END IF;

    -- 3. التحقق من نوع العملية
    IF p_transaction_type IS NOT NULL
       AND p_transaction_type NOT IN ('ADD', 'DEDUCT') THEN
        RAISE EXCEPTION 'INVALID_TRANSACTION_TYPE';
    END IF;

    -- 4. التحقق من سبب العملية
    IF p_reason IS NOT NULL
       AND p_reason NOT IN (
           'PACKAGE_RECHARGE',
           'SUBJECT_PURCHASE',
           'MISTAKEN_POINTS_REVERSAL',
           'REFUND'
       ) THEN
        RAISE EXCEPTION 'INVALID_TRANSACTION_REASON';
    END IF;

    -- 5. تحديد المنطقة الزمنية والتحقق منها
    v_timezone := COALESCE(
        NULLIF(pg_catalog.btrim(p_timezone), ''),
        'Asia/Damascus'
    );

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_timezone_names
        WHERE name = v_timezone
    ) THEN
        RAISE EXCEPTION 'INVALID_TIMEZONE';
    END IF;

    -- 6. تحويل بداية ونهاية الفترة إلى توقيت UTC
    IF p_date_from IS NOT NULL THEN
        v_from_ts :=
            p_date_from::TIMESTAMP AT TIME ZONE v_timezone;
    END IF;

    IF p_date_to IS NOT NULL THEN
        v_to_ts :=
            (p_date_to + 1)::TIMESTAMP AT TIME ZONE v_timezone;
    END IF;

    -- 7. حساب الإحصائيات داخل قاعدة البيانات
    SELECT pg_catalog.jsonb_build_object(
        'total_added',
        COALESCE(
            SUM(points_delta) FILTER (WHERE points_delta > 0),
            0
        ),

        'total_deducted',
        COALESCE(
            SUM(-points_delta) FILTER (WHERE points_delta < 0),
            0
        ),

        'net_points',
        COALESCE(SUM(points_delta), 0),

        'total_transactions',
        COUNT(*),

        'addition_count',
        COUNT(*) FILTER (WHERE transaction_type = 'ADD'),

        'deduction_count',
        COUNT(*) FILTER (WHERE transaction_type = 'DEDUCT')
    )
    INTO v_result
    FROM public.point_transactions
    WHERE
        (v_from_ts IS NULL OR created_at >= v_from_ts)
        AND
        (v_to_ts IS NULL OR created_at < v_to_ts)
        AND
        (p_user_id IS NULL OR user_id = p_user_id)
        AND
        (p_transaction_type IS NULL
            OR transaction_type = p_transaction_type)
        AND
        (p_reason IS NULL OR reason = p_reason);

    RETURN v_result;
END;
$$;


--
-- Name: admin_get_wallet_statistics_v2(date, date, uuid, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_wallet_statistics_v2(p_date_from date DEFAULT NULL::date, p_date_to date DEFAULT NULL::date, p_user_id uuid DEFAULT NULL::uuid, p_transaction_type text DEFAULT NULL::text, p_reason text DEFAULT NULL::text, p_timezone text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_result jsonb;
  v_from_ts timestamptz;
  v_to_ts timestamptz;
  v_timezone text;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  if p_date_from is not null and p_date_to is not null and p_date_from > p_date_to then
    raise exception 'INVALID_DATE_RANGE';
  end if;
  if p_transaction_type is not null and p_transaction_type not in ('ADD', 'DEDUCT') then
    raise exception 'INVALID_TRANSACTION_TYPE';
  end if;
  if p_reason is not null and p_reason not in (
       'PACKAGE_RECHARGE', 'MANUAL_RECHARGE', 'SUBJECT_PURCHASE',
       'MISTAKEN_POINTS_REVERSAL', 'REFUND') then
    raise exception 'INVALID_TRANSACTION_REASON';
  end if;
  v_timezone := coalesce(nullif(pg_catalog.btrim(p_timezone), ''), 'Asia/Damascus');
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = v_timezone) then
    raise exception 'INVALID_TIMEZONE';
  end if;
  if p_date_from is not null then
    v_from_ts := p_date_from::timestamp at time zone v_timezone;
  end if;
  if p_date_to is not null then
    v_to_ts := (p_date_to + 1)::timestamp at time zone v_timezone;
  end if;
  -- revenue per row = received amount if present, else the package price snapshot (SYP only is summed)
  with f as (
    select
      pt.reason,
      pt.transaction_type,
      pt.points_delta,
      coalesce(pt.received_amount, pt.package_price_snapshot) as rev_amount,
      coalesce(pt.received_currency, pt.currency_snapshot) as rev_currency
    from public.point_transactions as pt
    where (v_from_ts is null or pt.created_at >= v_from_ts)
      and (v_to_ts is null or pt.created_at < v_to_ts)
      and (p_user_id is null or pt.user_id = p_user_id)
      and (p_transaction_type is null or pt.transaction_type = p_transaction_type)
      and (p_reason is null or pt.reason = p_reason)
  )
  select pg_catalog.jsonb_build_object(
    -- same keys as v1
    'total_added', coalesce(sum(points_delta) filter (where points_delta > 0), 0),
    'total_deducted', coalesce(sum(-points_delta) filter (where points_delta < 0), 0),
    'net_points', coalesce(sum(points_delta), 0),
    'total_transactions', count(*),
    'addition_count', count(*) filter (where transaction_type = 'ADD'),
    'deduction_count', count(*) filter (where transaction_type = 'DEDUCT'),
    -- points lines (returns shown separately, never netted into revenue)
    'recharged_points', coalesce(sum(points_delta) filter (
        where reason in ('PACKAGE_RECHARGE', 'MANUAL_RECHARGE')), 0),
    'spent_points', coalesce(sum(-points_delta) filter (where reason = 'SUBJECT_PURCHASE'), 0),
    'refunded_points', coalesce(sum(points_delta) filter (where reason = 'REFUND'), 0),
    'reversed_points', coalesce(sum(-points_delta) filter (where reason = 'MISTAKEN_POINTS_REVERSAL'), 0),
    'net_recharged_points',
      coalesce(sum(points_delta) filter (where reason in ('PACKAGE_RECHARGE', 'MANUAL_RECHARGE')), 0)
      + coalesce(sum(points_delta) filter (where reason = 'MISTAKEN_POINTS_REVERSAL'), 0),
    -- revenue in SYP (gross; no automatic deduction of returns)
    'revenue_syp', coalesce(sum(rev_amount) filter (
        where reason in ('PACKAGE_RECHARGE', 'MANUAL_RECHARGE') and rev_currency = 'SYP'), 0),
    'revenue_manual_syp', coalesce(sum(rev_amount) filter (
        where reason = 'MANUAL_RECHARGE' and rev_currency = 'SYP'), 0),
    'revenue_package_syp', coalesce(sum(rev_amount) filter (
        where reason = 'PACKAGE_RECHARGE' and rev_currency = 'SYP'), 0),
    'revenue_tx_count', count(*) filter (
        where reason in ('PACKAGE_RECHARGE', 'MANUAL_RECHARGE') and rev_currency = 'SYP'),
    -- recharges that could not be priced / are not SYP (never dropped silently)
    'revenue_unpriced_count', count(*) filter (
        where reason in ('PACKAGE_RECHARGE', 'MANUAL_RECHARGE') and rev_amount is null),
    'revenue_other_currency_count', count(*) filter (
        where reason in ('PACKAGE_RECHARGE', 'MANUAL_RECHARGE')
          and rev_amount is not null and rev_currency is distinct from 'SYP')
  )
  into v_result
  from f;
  return v_result;
end;
$$;


--
-- Name: admin_grant_subject(uuid, text, text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_grant_subject(p_user_id uuid, p_subject_id text, p_reason text, p_idempotency_key uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_actor uuid := auth.uid();
  v_reason text := nullif(btrim(p_reason), '');
  v_existing record;
  v_profile record;
  v_term record;
  v_subj record;
  v_purchase_id uuid;
begin
  if v_actor is null or not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_user_id is null or p_idempotency_key is null or nullif(btrim(p_subject_id), '') is null then
    raise exception 'INVALID_INPUT';
  end if;
  if v_reason is null then raise exception 'REASON_REQUIRED'; end if;
  if char_length(v_reason) > 1000 then raise exception 'REASON_TOO_LONG'; end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text || ':' || p_idempotency_key::text, 0));

  select * into v_existing from public.subject_purchases
  where user_id = p_user_id and idempotency_key = p_idempotency_key;
  if found then
    if v_existing.subject_id <> p_subject_id or v_existing.source <> 'admin_grant' then
      raise exception 'IDEMPOTENCY_KEY_REUSED';
    end if;
    return jsonb_build_object(
      'success', true, 'replayed', true,
      'purchase_id', v_existing.id, 'subject_id', v_existing.subject_id,
      'term_id', v_existing.term_id, 'original_price', v_existing.original_price);
  end if;

  select id, username into v_profile
  from public.profiles where id = p_user_id and role = 'student' and deleted_at is null;
  if not found then raise exception 'STUDENT_NOT_FOUND'; end if;

  select t.id, t.name into v_term
  from public.terms t
  where t.starts_at <= now() and t.ends_at > now()
  order by t.starts_at desc limit 1;
  if not found then raise exception 'NO_CURRENT_TERM'; end if;

  select s.id, s.name, s.price_points into v_subj
  from public.subjects s where s.id = p_subject_id and s.is_published = true;
  if not found then raise exception 'SUBJECT_NOT_AVAILABLE'; end if;

  if exists (select 1 from public.subject_purchases sp
             where sp.user_id = p_user_id and sp.subject_id = p_subject_id and sp.term_id = v_term.id
               and sp.revoked_at is null) then
    raise exception 'ALREADY_OWNED';
  end if;

  begin
    insert into public.subject_purchases (
      user_id, subject_id, term_id, source, original_price, discount_percent, price_paid,
      idempotency_key, point_transaction_id, granted_by, grant_reason,
      username_snapshot, subject_name_snapshot)
    values (
      p_user_id, p_subject_id, v_term.id, 'admin_grant', v_subj.price_points, 0, 0,
      p_idempotency_key, null, v_actor, v_reason,
      v_profile.username, v_subj.name)
    returning id into v_purchase_id;
  exception when unique_violation then
    raise exception 'ALREADY_OWNED';
  end;

  perform public.log_admin_event('SUBJECT_GRANT', p_user_id, p_subject_id, v_term.id,
    jsonb_build_object('reason', v_reason, 'purchase_id', v_purchase_id));

  return jsonb_build_object(
    'success', true, 'replayed', false,
    'purchase_id', v_purchase_id, 'subject_id', p_subject_id,
    'term_id', v_term.id, 'original_price', v_subj.price_points);
end $$;


--
-- Name: admin_list_students(text, integer, integer, integer, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_list_students(p_search text DEFAULT NULL::text, p_academic_year integer DEFAULT NULL::integer, p_limit integer DEFAULT 30, p_offset integer DEFAULT 0, p_include_test boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_search text := nullif(btrim(p_search), '');
  v_pattern text;
  v_total bigint;
  v_students jsonb;
  v_year_counts jsonb;
begin
  if auth.uid() is null or not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_limit is null or p_limit < 1 or p_limit > 50 then raise exception 'INVALID_PAGE_LIMIT'; end if;
  if p_offset is null or p_offset < 0 then raise exception 'INVALID_PAGE_OFFSET'; end if;
  if p_academic_year is not null and (p_academic_year < 1 or p_academic_year > 5) then
    raise exception 'INVALID_ACADEMIC_YEAR';
  end if;
  if v_search is not null and char_length(v_search) > 30 then raise exception 'INVALID_SEARCH'; end if;

  if v_search is not null then
    v_pattern := '%' || replace(replace(replace(v_search, '\', '\\'), '%', '\%'), '_', '\_') || '%';
  end if;

  select count(*) into v_total
  from public.profiles pr
  where pr.role = 'student' and pr.deleted_at is null
    and (coalesce(p_include_test, false) or not pr.is_test)
    and (p_academic_year is null or pr.academic_year = p_academic_year)
    and (v_pattern is null or pr.username ilike v_pattern);

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', s.id,
           'username', s.username,
           'academic_year', s.academic_year,
           'created_at', s.created_at,
           'last_seen_at', s.last_seen_at,
           'is_disabled', s.is_disabled,
           'is_test', s.is_test,
           'balance', s.balance
         ) order by s.created_at desc, s.id desc), '[]'::jsonb)
  into v_students
  from (
    select pr.id, pr.username, pr.academic_year, pr.created_at, pr.last_seen_at,
           pr.is_disabled, pr.is_test, coalesce(w.balance, 0) as balance
    from public.profiles pr
    left join public.wallets w on w.user_id = pr.id
    where pr.role = 'student' and pr.deleted_at is null
      and (coalesce(p_include_test, false) or not pr.is_test)
      and (p_academic_year is null or pr.academic_year = p_academic_year)
      and (v_pattern is null or pr.username ilike v_pattern)
    order by pr.created_at desc, pr.id desc
    limit p_limit offset p_offset
  ) s;

  select coalesce(jsonb_agg(jsonb_build_object(
           'academic_year', y.academic_year, 'student_count', y.c
         ) order by y.academic_year), '[]'::jsonb)
  into v_year_counts
  from (
    select pr.academic_year, count(*) as c
    from public.profiles pr
    where pr.role = 'student' and pr.deleted_at is null
      and (coalesce(p_include_test, false) or not pr.is_test)
    group by pr.academic_year
  ) y;

  return jsonb_build_object('students', v_students, 'total_count', v_total, 'year_counts', v_year_counts);
end $$;


--
-- Name: admin_refund_transaction(uuid, text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_refund_transaction(p_transaction_id uuid, p_notes text, p_idempotency_key uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_actor uuid := auth.uid();
  v_notes text := nullif(btrim(p_notes), '');
  v_payload jsonb;
  v_existing record;
  v_orig record;
  v_profile record;
  v_wallet record;
  v_points integer;
  v_balance_after integer;
  v_refund_id uuid;
  v_revoked_id uuid;
  v_revoked_subject text;
begin
  if v_actor is null or not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_transaction_id is null or p_idempotency_key is null then raise exception 'INVALID_INPUT'; end if;
  if v_notes is null then raise exception 'REASON_REQUIRED'; end if;
  if char_length(v_notes) > 1000 then raise exception 'NOTES_TOO_LONG'; end if;

  perform pg_advisory_xact_lock(hashtextextended(p_idempotency_key::text, 0));

  v_payload := jsonb_build_object('transaction_id', p_transaction_id, 'reason', 'REFUND', 'notes', v_notes);

  select * into v_existing from public.point_transactions where idempotency_key = p_idempotency_key;
  if found then
    if v_existing.request_payload <> v_payload then raise exception 'IDEMPOTENCY_KEY_REUSED'; end if;
    select sp.id, sp.subject_id into v_revoked_id, v_revoked_subject
      from public.subject_purchases sp where sp.refund_transaction_id = v_existing.id;
    return jsonb_build_object(
      'success', true, 'replayed', true,
      'transaction_id', v_existing.id,
      'related_transaction_id', v_existing.related_transaction_id,
      'balance_before', v_existing.balance_before,
      'balance_after', v_existing.balance_after,
      'points_delta', v_existing.points_delta,
      'revoked_purchase_id', v_revoked_id,
      'revoked_subject_id', v_revoked_subject);
  end if;

  select * into v_orig from public.point_transactions where id = p_transaction_id for update;
  if not found then raise exception 'TRANSACTION_NOT_FOUND'; end if;
  if v_orig.user_id is null
     or v_orig.transaction_type <> 'DEDUCT'
     or v_orig.reason not in ('SUBJECT_PURCHASE', 'MISTAKEN_POINTS_REVERSAL') then
    raise exception 'NOT_REFUNDABLE';
  end if;
  if exists (select 1 from public.point_transactions r
             where r.reason = 'REFUND' and r.related_transaction_id = v_orig.id) then
    raise exception 'ALREADY_REFUNDED';
  end if;

  select id, username, display_name, role into v_profile
  from public.profiles where id = v_orig.user_id for update;
  if not found or v_profile.role <> 'student' then raise exception 'STUDENT_NOT_FOUND'; end if;

  insert into public.wallets (user_id, balance) values (v_orig.user_id, 0)
  on conflict (user_id) do nothing;
  select * into v_wallet from public.wallets where user_id = v_orig.user_id for update;

  v_points := abs(v_orig.points_delta);
  v_balance_after := v_wallet.balance + v_points;

  update public.wallets set balance = v_balance_after, updated_at = now()
  where user_id = v_orig.user_id;

  insert into public.point_transactions (
    user_id, username_snapshot, display_name_snapshot, transaction_type, reason,
    points_delta, balance_before, balance_after, notes, created_by,
    idempotency_key, request_payload, related_transaction_id)
  values (
    v_orig.user_id, v_profile.username, v_profile.display_name, 'ADD', 'REFUND',
    v_points, v_wallet.balance, v_balance_after, v_notes, v_actor,
    p_idempotency_key, v_payload, v_orig.id)
  returning id into v_refund_id;

  -- Lock the subject: revoke the purchase that paid with the refunded transaction
  if v_orig.reason = 'SUBJECT_PURCHASE' then
    update public.subject_purchases
       set revoked_at = now(), revoked_by = v_actor, refund_transaction_id = v_refund_id
     where point_transaction_id = v_orig.id and revoked_at is null
    returning id, subject_id into v_revoked_id, v_revoked_subject;
  end if;

  perform public.log_admin_event('POINTS_REFUND', v_orig.user_id, null, null,
    jsonb_build_object('original_transaction_id', v_orig.id, 'refund_transaction_id', v_refund_id,
                       'points', v_points, 'notes', v_notes,
                       'revoked_purchase_id', v_revoked_id, 'revoked_subject_id', v_revoked_subject));

  return jsonb_build_object(
    'success', true, 'replayed', false,
    'transaction_id', v_refund_id,
    'related_transaction_id', v_orig.id,
    'balance_before', v_wallet.balance,
    'balance_after', v_balance_after,
    'points_delta', v_points,
    'revoked_purchase_id', v_revoked_id,
    'revoked_subject_id', v_revoked_subject);
end $$;


--
-- Name: admin_set_disabled(uuid, boolean, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_set_disabled(p_user_id uuid, p_disabled boolean, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_role text; v_reason text := nullif(btrim(p_reason), '');
begin
  if not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_user_id = auth.uid() then raise exception 'CANNOT_DISABLE_SELF'; end if;
  if v_reason is null then raise exception 'REASON_REQUIRED'; end if;
  select role into v_role from public.profiles where id = p_user_id and deleted_at is null;
  if not found then raise exception 'USER_NOT_FOUND'; end if;
  if v_role = 'admin' then raise exception 'CANNOT_DISABLE_ADMIN'; end if;

  update public.profiles
     set is_disabled = p_disabled,
         disabled_reason = case when p_disabled then v_reason else null end,
         updated_at = now()
   where id = p_user_id;
  update auth.users
     set banned_until = case when p_disabled then now() + interval '100 years' else null end
   where id = p_user_id;
  if p_disabled then delete from auth.sessions where user_id = p_user_id; end if;

  perform public.log_admin_event(
    case when p_disabled then 'ACCOUNT_DISABLE' else 'ACCOUNT_ENABLE' end,
    p_user_id, null, null, jsonb_build_object('reason', v_reason));
end $$;


--
-- Name: admin_set_point_package_active(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_set_point_package_active(p_package_id uuid, p_is_active boolean) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    v_package public.point_packages%ROWTYPE;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'ADMIN_ONLY';
    END IF;

    IF p_package_id IS NULL OR p_is_active IS NULL THEN
        RAISE EXCEPTION 'INVALID_PACKAGE_INPUT';
    END IF;

    UPDATE public.point_packages
    SET is_active = p_is_active,
        updated_at = pg_catalog.now()
    WHERE id = p_package_id
    RETURNING * INTO v_package;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'PACKAGE_NOT_FOUND';
    END IF;

    RETURN pg_catalog.to_jsonb(v_package);
END;
$$;


--
-- Name: admin_shift_chapter_orders(uuid, integer, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_shift_chapter_orders(p_unit_id uuid, p_from integer, p_except uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_n integer := 0;
begin
  if not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_unit_id is null or p_from is null or p_from < 0 or p_except is null then
    raise exception 'INVALID_INPUT';
  end if;
  if exists (select 1 from public.course_chapters c
             where c.unit_id = p_unit_id and c.order_index = p_from and c.id <> p_except) then
    update public.course_chapters c set order_index = c.order_index + 1
     where c.unit_id = p_unit_id and c.order_index >= p_from and c.id <> p_except;
    get diagnostics v_n = row_count;
  end if;
  return v_n;
end;
$$;


--
-- Name: admin_shift_lesson_orders(uuid, uuid, integer, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_shift_lesson_orders(p_unit_id uuid, p_chapter_id uuid, p_from integer, p_except uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_n integer := 0;
begin
  if not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_unit_id is null or p_from is null or p_from < 0 or p_except is null then
    raise exception 'INVALID_INPUT';
  end if;
  if exists (select 1 from public.course_lessons l
             where l.unit_id = p_unit_id and l.chapter_id is not distinct from p_chapter_id
               and l.order_index = p_from and l.id <> p_except) then
    update public.course_lessons l set order_index = l.order_index + 1
     where l.unit_id = p_unit_id and l.chapter_id is not distinct from p_chapter_id
       and l.order_index >= p_from and l.id <> p_except;
    get diagnostics v_n = row_count;
  end if;
  return v_n;
end;
$$;


--
-- Name: admin_shift_lesson_pdf_orders(uuid, integer, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_shift_lesson_pdf_orders(p_lesson_id uuid, p_from integer, p_except uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_n integer := 0;
begin
  if not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_lesson_id is null or p_from is null or p_from < 0 or p_except is null then
    raise exception 'INVALID_INPUT';
  end if;
  if exists (select 1 from public.lesson_pdfs p
             where p.lesson_id = p_lesson_id and p.order_index = p_from and p.id <> p_except) then
    update public.lesson_pdfs p set order_index = p.order_index + 1
     where p.lesson_id = p_lesson_id and p.order_index >= p_from and p.id <> p_except;
    get diagnostics v_n = row_count;
  end if;
  return v_n;
end;
$$;


--
-- Name: admin_shift_question_file_orders(text, text, integer, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_shift_question_file_orders(p_subject_id text, p_category text, p_from integer, p_except uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_n integer := 0;
begin
  if not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  if p_subject_id is null or p_category is null
     or p_category not in ('past_exams','unasked')
     or p_from is null or p_from < 0 or p_except is null then
    raise exception 'INVALID_INPUT';
  end if;
  -- shift only when the wanted order is already taken by another file
  if exists (select 1 from public.question_files q
             where q.subject_id = p_subject_id and q.category = p_category
               and q.order_index = p_from and q.id <> p_except) then
    update public.question_files q
       set order_index = q.order_index + 1
     where q.subject_id = p_subject_id and q.category = p_category
       and q.order_index >= p_from and q.id <> p_except;
    get diagnostics v_n = row_count;
  end if;
  return v_n;
end;
$$;


--
-- Name: admin_shift_unit_orders(text, text, integer, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_shift_unit_orders(p_subject_id text, p_track text, p_from integer, p_except uuid) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_n integer := 0;
begin
  if not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_subject_id is null or p_track is null or p_track not in ('theory','practical')
     or p_from is null or p_from < 0 or p_except is null then
    raise exception 'INVALID_INPUT';
  end if;
  if exists (select 1 from public.course_units u
             where u.subject_id = p_subject_id and u.track = p_track
               and u.order_index = p_from and u.id <> p_except) then
    update public.course_units u set order_index = u.order_index + 1
     where u.subject_id = p_subject_id and u.track = p_track
       and u.order_index >= p_from and u.id <> p_except;
    get diagnostics v_n = row_count;
  end if;
  return v_n;
end;
$$;


--
-- Name: admin_unbind_device(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_unbind_device(p_user_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_dev record;
begin
  if not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  delete from public.user_devices where user_id = p_user_id returning * into v_dev;
  if not found then raise exception 'NO_DEVICE_BOUND'; end if;
  delete from auth.sessions where user_id = p_user_id;
  perform public.log_admin_event('DEVICE_UNBIND', p_user_id, null, null,
    jsonb_build_object('device_model', v_dev.device_model, 'transfer_count', v_dev.transfer_count));
end $$;


--
-- Name: admin_update_point_package(uuid, text, integer, numeric, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_update_point_package(p_package_id uuid, p_name text, p_points integer, p_price numeric, p_currency text, p_order_index integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_package public.point_packages%rowtype;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'ADMIN_ONLY';
  end if;
  -- SYP is the only allowed currency
  if p_package_id is null
     or p_name is null
     or pg_catalog.btrim(p_name) = ''
     or pg_catalog.char_length(pg_catalog.btrim(p_name)) > 100
     or p_points is null
     or p_points <= 0
     or p_price is null
     or p_price < 0
     or p_price = 'NaN'::numeric
     or p_currency is null
     or p_currency <> 'SYP' then
    raise exception 'INVALID_PACKAGE_INPUT';
  end if;
  update public.point_packages
  set name = pg_catalog.btrim(p_name),
      points = p_points,
      price = p_price,
      currency = p_currency,
      order_index = coalesce(p_order_index, 0),
      updated_at = pg_catalog.now()
  where id = p_package_id
  returning * into v_package;
  if not found then
    raise exception 'PACKAGE_NOT_FOUND';
  end if;
  return pg_catalog.to_jsonb(v_package);
end;
$$;


--
-- Name: admin_update_points_pricing(integer, numeric, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_update_points_pricing(p_quantity integer, p_price numeric, p_currency text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if auth.uid() is null or not exists (
    select 1 from public.profiles where id = auth.uid() and role = 'admin'
  ) then
    raise exception 'ADMIN_ONLY';
  end if;
  if p_quantity is null or p_quantity <= 0 then
    raise exception 'INVALID_POINTS_QUANTITY';
  end if;
  if p_price is null or p_price < 0 then
    raise exception 'INVALID_POINTS_PRICE';
  end if;
  -- SYP is the only allowed currency
  if p_currency is null or p_currency <> 'SYP' then
    raise exception 'INVALID_CURRENCY';
  end if;
  -- lock to prevent concurrent updates of the settings row
  perform pg_advisory_xact_lock(712839210451);
  update public.platform_settings
  set default_points_quantity = p_quantity,
      default_points_price = p_price,
      default_points_currency = p_currency,
      updated_at = now(),
      updated_by = auth.uid()
  where id = 1;
  if not found then
    raise exception 'PLATFORM_SETTINGS_ROW_NOT_FOUND';
  end if;
end;
$$;


--
-- Name: admin_update_subject_price(text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_update_subject_price(p_subject_id text, p_price integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_old int;
begin
  if not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_price is null or p_price < 0 or p_price > 100000 then raise exception 'INVALID_PRICE'; end if;
  select price_points into v_old from public.subjects where id = p_subject_id for update;
  if not found then raise exception 'SUBJECT_NOT_FOUND'; end if;
  if v_old = p_price then
    return jsonb_build_object('changed', false, 'price', v_old);
  end if;
  update public.subjects set price_points = p_price where id = p_subject_id;
  perform public.log_admin_event('SUBJECT_PRICE_UPDATE', null, p_subject_id, null,
    jsonb_build_object('old', v_old, 'new', p_price));
  return jsonb_build_object('changed', true, 'old', v_old, 'price', p_price);
end $$;


--
-- Name: admin_update_telegram_settings(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_update_telegram_settings(p_telegram_bot_username text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
DECLARE
    v_username TEXT;
BEGIN
    -- التحقق من صلاحية المشرف
    IF auth.uid() IS NULL OR NOT EXISTS (
        SELECT 1 
        FROM public.profiles 
        WHERE id = auth.uid() AND role = 'admin'
    ) THEN
        RAISE EXCEPTION 'ADMIN_ONLY';
    END IF;

    -- تنظيف المعرف واستخراجه من أي رابط مدخل
    IF p_telegram_bot_username IS NULL OR btrim(p_telegram_bot_username) = '' THEN
        v_username := NULL;
    ELSE
        v_username := btrim(p_telegram_bot_username);
        v_username := regexp_replace(v_username, '^https?://(www\.)?t\.me/', '', 'i');
        v_username := regexp_replace(v_username, '^t\.me/', '', 'i');
        v_username := regexp_replace(v_username, '^@', '');
        v_username := lower(v_username);

        IF v_username !~ '^[a-z0-9_]{5,32}$' THEN
            RAISE EXCEPTION 'INVALID_TELEGRAM_USERNAME';
        END IF;
    END IF;

    -- قفل لمنع التحديث المتزامن
    PERFORM pg_advisory_xact_lock(712839210451);

    UPDATE public.platform_settings 
    SET telegram_bot_username = v_username,
        updated_at            = now(),
        updated_by            = auth.uid()
    WHERE id = 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'PLATFORM_SETTINGS_ROW_NOT_FOUND';
    END IF;
END;
$_$;


--
-- Name: admin_upsert_term(uuid, text, timestamp with time zone, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_upsert_term(p_id uuid, p_name text, p_starts_at timestamp with time zone, p_ends_at timestamp with time zone) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.admin_upsert_term_v2(p_id, p_name, p_starts_at, p_ends_at, null::smallint);
$$;


--
-- Name: admin_upsert_term_v2(uuid, text, timestamp with time zone, timestamp with time zone, smallint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_upsert_term_v2(p_id uuid, p_name text, p_starts_at timestamp with time zone, p_ends_at timestamp with time zone, p_semester smallint) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_old record; v_next record; v_row record; v_min int; v_start timestamptz;
  v_name text := nullif(btrim(p_name), '');
  v_sem smallint;
begin
  if not public.is_admin() then raise exception 'ADMIN_ONLY'; end if;
  if p_semester is not null and p_semester not in (1, 2) then raise exception 'INVALID_SEMESTER'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('terms', 0));
  select term_min_notice_days into v_min from public.platform_settings where id = 1;
  if p_ends_at is null or p_ends_at <= now() then raise exception 'END_IN_PAST'; end if;
  if p_id is null then
    if v_name is null then raise exception 'NAME_REQUIRED'; end if;
    select max(ends_at) into v_start from public.terms;
    if v_start is null then
      if p_starts_at is null then raise exception 'START_REQUIRED'; end if;
      if p_semester is null then raise exception 'SEMESTER_REQUIRED'; end if;
      v_start := p_starts_at;
      v_sem := p_semester;
    else
      -- default: opposite of the last term
      v_sem := coalesce(p_semester, (select (3 - t.semester)::smallint from public.terms t order by t.ends_at desc limit 1));
    end if;
    if p_ends_at <= v_start + interval '1 day' then raise exception 'END_BEFORE_START'; end if;
    insert into public.terms (name, starts_at, ends_at, end_confirmed, created_by, semester)
    values (v_name, v_start, p_ends_at, true, auth.uid(), v_sem) returning * into v_row;
    perform public.log_admin_event('TERM_CREATE', null, null, v_row.id,
      jsonb_build_object('name', v_row.name, 'starts_at', v_row.starts_at, 'ends_at', v_row.ends_at, 'semester', v_row.semester));
  else
    select * into v_old from public.terms where id = p_id for update;
    if not found then raise exception 'TERM_NOT_FOUND'; end if;
    if v_old.ends_at <= now() then raise exception 'TERM_ALREADY_ENDED'; end if;
    -- the semester can change only before the term starts; sending the same value is always fine
    v_sem := coalesce(p_semester, v_old.semester);
    if v_sem <> v_old.semester and v_old.starts_at <= now() then raise exception 'SEMESTER_LOCKED'; end if;
    if p_ends_at <= v_old.starts_at + interval '1 day' then raise exception 'END_BEFORE_START'; end if;
    if v_old.starts_at <= now() and p_ends_at < v_old.ends_at
       and p_ends_at < now() + make_interval(days => v_min) then
      raise exception 'END_TOO_SOON';
    end if;
    select * into v_next from public.terms where starts_at = v_old.ends_at for update;
    if found then
      if p_ends_at >= v_next.ends_at - interval '1 day' then raise exception 'END_OVERLAPS_NEXT'; end if;
      if p_ends_at > v_old.ends_at then
        update public.terms set starts_at = p_ends_at where id = v_next.id;
        update public.terms set ends_at = p_ends_at, end_confirmed = true,
               name = coalesce(v_name, name), semester = v_sem where id = v_old.id returning * into v_row;
      else
        update public.terms set ends_at = p_ends_at, end_confirmed = true,
               name = coalesce(v_name, name), semester = v_sem where id = v_old.id returning * into v_row;
        update public.terms set starts_at = p_ends_at where id = v_next.id;
      end if;
    else
      update public.terms set ends_at = p_ends_at, end_confirmed = true,
             name = coalesce(v_name, name), semester = v_sem where id = v_old.id returning * into v_row;
    end if;
    perform public.log_admin_event('TERM_UPDATE', null, null, v_row.id,
      jsonb_build_object('old_ends_at', v_old.ends_at, 'new_ends_at', v_row.ends_at,
                         'old_name', v_old.name, 'new_name', v_row.name,
                         'old_semester', v_old.semester, 'new_semester', v_row.semester,
                         'days_remaining', ceil(extract(epoch from (v_row.ends_at - now())) / 86400)));
  end if;
  return to_jsonb(v_row);
end $$;


--
-- Name: apply_wallet_transaction(uuid, text, text, integer, uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.apply_wallet_transaction(p_user_id uuid, p_transaction_type text, p_reason text, p_points integer, p_idempotency_key uuid, p_package_id uuid DEFAULT NULL::uuid, p_notes text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    v_actor UUID;
    v_profile RECORD;
    v_wallet RECORD;
    v_package RECORD;
    v_existing RECORD;
    v_delta INTEGER;
    v_balance_after INTEGER;
    v_payload JSONB;
    v_transaction_id UUID;
BEGIN
    -- 1. التحقق من هوية المشرف
    v_actor := auth.uid();

    IF v_actor IS NULL OR NOT public.is_admin() THEN
        RAISE EXCEPTION 'ADMIN_ONLY';
    END IF;

    -- 2. التحقق من صحة المدخلات الأساسية
    IF p_user_id IS NULL
       OR p_idempotency_key IS NULL
       OR p_points IS NULL
       OR p_points <= 0 THEN
        RAISE EXCEPTION 'INVALID_INPUT';
    END IF;

    -- 3. التحقق من نوع العملية
    IF p_transaction_type IS NULL
       OR p_transaction_type NOT IN ('ADD', 'DEDUCT') THEN
        RAISE EXCEPTION 'INVALID_TRANSACTION_TYPE';
    END IF;

    -- 4. التحقق من سبب الإضافة
    IF p_transaction_type = 'ADD' THEN
        IF p_reason IS NULL
           OR p_reason NOT IN (
               'PACKAGE_RECHARGE'
           ) THEN
            RAISE EXCEPTION 'INVALID_ADD_REASON';
        END IF;
    END IF;

    -- 5. التحقق من سبب الخصم
    IF p_transaction_type = 'DEDUCT' THEN
        IF p_reason IS NULL
           OR p_reason NOT IN (
               'MISTAKEN_POINTS_REVERSAL'
           ) THEN
            RAISE EXCEPTION 'INVALID_DEDUCT_REASON';
        END IF;
    END IF;

    -- 6. منع الملاحظات الطويلة
    IF p_notes IS NOT NULL
       AND pg_catalog.char_length(p_notes) > 1000 THEN
        RAISE EXCEPTION 'NOTES_TOO_LONG';
    END IF;

    -- 7. منع ربط باقة بعملية خصم
    IF p_transaction_type = 'DEDUCT'
       AND p_package_id IS NOT NULL THEN
        RAISE EXCEPTION 'PACKAGE_NOT_ALLOWED_FOR_DEDUCTION';
    END IF;

    -- 8. قفل استشاري لمنع تكرار الطلبات المتزامنة
    PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(p_idempotency_key::TEXT, 0)
    );

    -- 9. تكوين بصمة الطلب
    v_payload := pg_catalog.jsonb_build_object(
        'user_id', p_user_id,
        'transaction_type', p_transaction_type,
        'reason', p_reason,
        'points', p_points,
        'package_id', p_package_id,
        'notes', NULLIF(pg_catalog.btrim(p_notes), '')
    );

    -- 10. التحقق من تكرار مفتاح العملية
    SELECT *
    INTO v_existing
    FROM public.point_transactions
    WHERE idempotency_key = p_idempotency_key;

    IF FOUND THEN
        IF v_existing.request_payload <> v_payload THEN
            RAISE EXCEPTION 'IDEMPOTENCY_KEY_REUSED';
        END IF;

        RETURN pg_catalog.jsonb_build_object(
            'success', TRUE,
            'replayed', TRUE,
            'transaction_id', v_existing.id,
            'balance_before', v_existing.balance_before,
            'balance_after', v_existing.balance_after,
            'points_delta', v_existing.points_delta
        );
    END IF;

    -- 11. التأكد من وجود الحساب وأن المستفيد طالب
    SELECT id, username, display_name, role
    INTO v_profile
    FROM public.profiles
    WHERE id = p_user_id
    FOR UPDATE;

    IF NOT FOUND OR v_profile.role <> 'student' THEN
        RAISE EXCEPTION 'STUDENT_NOT_FOUND';
    END IF;

    -- 12. إنشاء المحفظة عند غيابها
    INSERT INTO public.wallets (user_id, balance)
    VALUES (p_user_id, 0)
    ON CONFLICT (user_id) DO NOTHING;

    -- 13. قفل المحفظة
    SELECT *
    INTO v_wallet
    FROM public.wallets
    WHERE user_id = p_user_id
    FOR UPDATE;
    -- 14. التحقق من الباقة إن وجدت
    IF p_package_id IS NOT NULL THEN
        IF p_transaction_type <> 'ADD'
           OR p_reason <> 'PACKAGE_RECHARGE' THEN
            RAISE EXCEPTION 'INVALID_PACKAGE_USAGE';
        END IF;

        SELECT *
        INTO v_package
        FROM public.point_packages
        WHERE id = p_package_id
          AND is_active = TRUE
        FOR SHARE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'PACKAGE_NOT_AVAILABLE';
        END IF;

        IF v_package.points <> p_points THEN
            RAISE EXCEPTION 'PACKAGE_POINTS_MISMATCH';
        END IF;
    END IF;

    -- 15. حساب التغيير والتحقق من الرصيد
    v_delta := CASE
        WHEN p_transaction_type = 'ADD' THEN p_points
        ELSE -p_points
    END;

    v_balance_after := v_wallet.balance + v_delta;

    IF v_balance_after < 0 THEN
        RAISE EXCEPTION 'INSUFFICIENT_POINTS';
    END IF;

    -- 16. تحديث الرصيد
    UPDATE public.wallets
    SET balance = v_balance_after,
        updated_at = NOW()
    WHERE user_id = p_user_id;

    -- 17. تسجيل المعاملة المالية
    INSERT INTO public.point_transactions (
        user_id,
        username_snapshot,
        display_name_snapshot,
        transaction_type,
        reason,
        points_delta,
        balance_before,
        balance_after,
        package_id,
        package_name_snapshot,
        package_points_snapshot,
        package_price_snapshot,
        currency_snapshot,
        notes,
        created_by,
        idempotency_key,
        request_payload
    )
    VALUES (
        p_user_id,
        v_profile.username,
        v_profile.display_name,
        p_transaction_type,
        p_reason,
        v_delta,
        v_wallet.balance,
        v_balance_after,
        p_package_id,
        CASE WHEN p_package_id IS NOT NULL THEN v_package.name END,
        CASE WHEN p_package_id IS NOT NULL THEN v_package.points END,
        CASE WHEN p_package_id IS NOT NULL THEN v_package.price END,
        CASE WHEN p_package_id IS NOT NULL THEN v_package.currency END,
        NULLIF(pg_catalog.btrim(p_notes), ''),
        v_actor,
        p_idempotency_key,
        v_payload
    )
    RETURNING id INTO v_transaction_id;

    -- 18. إرجاع نتيجة العملية
    RETURN pg_catalog.jsonb_build_object(
        'success', TRUE,
        'replayed', FALSE,
        'transaction_id', v_transaction_id,
        'balance_before', v_wallet.balance,
        'balance_after', v_balance_after,
        'points_delta', v_delta
    );
END;
$$;


--
-- Name: block_audit_mutation(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.block_audit_mutation() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin raise exception 'AUDIT_LOG_IMMUTABLE'; end $$;


--
-- Name: check_signup_availability(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_signup_availability(p_username text, p_email text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_norm text := public.normalize_gmail(p_email);
  v_uname text := lower(btrim(p_username));
  v_id uuid;
  v_confirmed timestamptz;
  v_created timestamptz;
  v_role text;
begin
  if v_norm is null then return 'EMAIL_NOT_GMAIL'; end if;
  if v_uname !~ '^[a-z0-9_]{3,30}$' then return 'USERNAME_INVALID'; end if;
  -- 1) username conflict
  select u.id, u.email_confirmed_at, u.created_at, p.role into v_id, v_confirmed, v_created, v_role
    from public.profiles p join auth.users u on u.id = p.id
   where lower(p.username) = v_uname;
  if found then
    if v_confirmed is null and v_created < now() - interval '5 minutes'
       and coalesce(v_role, 'student') = 'student'
       and not exists (select 1 from public.point_transactions t where t.user_id = v_id)
       and not exists (select 1 from public.subject_purchases s where s.user_id = v_id)
       and coalesce((select w.balance from public.wallets w where w.user_id = v_id), 0) = 0 then
      delete from auth.users where id = v_id;
    else
      return 'USERNAME_ALREADY_EXISTS';
    end if;
  end if;
  -- 2) email conflict (normalized)
  select u.id, u.email_confirmed_at, u.created_at, p.role into v_id, v_confirmed, v_created, v_role
    from public.gmail_identities g join auth.users u on u.id = g.user_id
    left join public.profiles p on p.id = u.id
   where g.normalized_email = v_norm;
  if found then
    if v_confirmed is null and v_created < now() - interval '5 minutes'
       and coalesce(v_role, 'student') = 'student'
       and not exists (select 1 from public.point_transactions t where t.user_id = v_id)
       and not exists (select 1 from public.subject_purchases s where s.user_id = v_id)
       and coalesce((select w.balance from public.wallets w where w.user_id = v_id), 0) = 0 then
      delete from auth.users where id = v_id;
    else
      return 'EMAIL_UNAVAILABLE';
    end if;
  end if;
  return 'OK';
end $_$;


--
-- Name: cleanup_unconfirmed_accounts(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cleanup_unconfirmed_accounts() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_count integer;
begin
  with doomed as (
    select u.id from auth.users u
    where u.email_confirmed_at is null
      and u.created_at < now() - interval '7 days'
  ), del as (
    delete from auth.users where id in (select id from doomed) returning 1
  )
  select count(*) into v_count from del;
  return v_count;
end $$;


--
-- Name: course_units_lock_track(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.course_units_lock_track() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if new.track is distinct from old.track then
    raise exception 'TRACK_IMMUTABLE';
  end if;
  return new;
end;
$$;


--
-- Name: create_student_wallet(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_student_wallet() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
    IF NEW.role = 'student' THEN
        INSERT INTO public.wallets (user_id, balance)
        VALUES (NEW.id, 0)
        ON CONFLICT (user_id) DO NOTHING;
    END IF;

    RETURN NEW;
END;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: terms; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.terms (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    starts_at timestamp with time zone NOT NULL,
    ends_at timestamp with time zone NOT NULL,
    end_confirmed boolean DEFAULT false NOT NULL,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    semester smallint NOT NULL,
    CONSTRAINT terms_name_check CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 100))),
    CONSTRAINT terms_range_check CHECK ((ends_at > starts_at)),
    CONSTRAINT terms_semester_check CHECK ((semester = ANY (ARRAY[1, 2])))
);


--
-- Name: current_term(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.current_term() RETURNS public.terms
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select t from public.terms t where t.starts_at <= now() and now() < t.ends_at limit 1;
$$;


--
-- Name: current_terms_version(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.current_terms_version() RETURNS integer
    LANGUAGE sql IMMUTABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$ select 1 $$;


--
-- Name: ensure_next_term(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ensure_next_term() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_cur record; v_start timestamptz; v_target timestamptz;
  v_end timestamptz; v_name text; v_m text[]; v_sem smallint;
begin
  select * into v_cur from public.terms
   where starts_at <= now() and now() < ends_at limit 1;
  if not found then return; end if;
  if exists (select 1 from public.terms where starts_at >= v_cur.ends_at) then return; end if;
  v_m := regexp_match(v_cur.name, '(\d{4})/(\d{4})');
  if v_cur.name like 'فصل أول%' and v_m is not null then
    v_name := 'فصل ثاني ' || v_m[1] || '/' || v_m[2];
  elsif v_cur.name like 'فصل ثاني%' and v_m is not null then
    v_name := 'فصل أول ' || v_m[2] || '/' || (v_m[2]::int + 1)::text;
  else
    v_name := 'فصل قادم';
  end if;
  -- opposite of the current term (1 -> 2, 2 -> 1)
  v_sem := (3 - coalesce(v_cur.semester, 2))::smallint;
  v_start  := v_cur.ends_at;
  v_target := v_start + interval '5 months';
  select c into v_end from (
    select make_date(y, 4, 5)::timestamptz as c
      from generate_series(extract(year from v_target)::int - 1, extract(year from v_target)::int + 1) y
    union all
    select make_date(y, 10, 20)::timestamptz
      from generate_series(extract(year from v_target)::int - 1, extract(year from v_target)::int + 1) y
  ) x
  where c > v_start + interval '30 days'
  order by abs(extract(epoch from (c - v_target))) limit 1;
  insert into public.terms (name, starts_at, ends_at, end_confirmed, semester)
  values (v_name, v_start, v_end, false, v_sem)
  on conflict do nothing;
end $$;


--
-- Name: get_app_status(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_app_status() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'min_version_code', min_version_code,
    'recommended_version_code', recommended_version_code,
    'apk_download_url', apk_download_url)
  from public.platform_settings where id = 1;
$$;


--
-- Name: get_student_content_tree(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_student_content_tree() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := (select auth.uid());
  v_term uuid;
  v_result jsonb;
begin
  -- Gate: signed-in, non-admin, active student
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if public.is_admin() then raise exception 'STUDENTS_ONLY'; end if;
  if not exists (select 1 from public.profiles p where p.id = v_uid and p.deleted_at is null) then
    raise exception 'ACCOUNT_UNAVAILABLE';
  end if;
  if exists (select 1 from public.profiles p where p.id = v_uid and p.is_disabled) then
    raise exception 'ACCOUNT_DISABLED';
  end if;

  -- Current term: same time window as has_subject_access
  select t.id into v_term
  from public.terms t
  where t.starts_at <= now() and now() < t.ends_at
  order by t.starts_at desc
  limit 1;
  if v_term is null then raise exception 'NO_CURRENT_TERM'; end if;

  with owned as (
    -- Active (non-revoked) purchases of published subjects in the current term
    select s.*
    from public.subjects s
    join public.subject_purchases sp on sp.subject_id = s.id
    where sp.user_id = v_uid and sp.term_id = v_term
      and sp.revoked_at is null and s.is_published = true
  ),
  units as (
    select u.* from public.course_units u
    join owned o on o.id = u.subject_id
    where u.is_published = true
  ),
  chapters as (
    select c.* from public.course_chapters c
    join units u on u.id = c.unit_id and u.subject_id = c.subject_id
    where c.is_published = true
  ),
  lessons as (
    -- A lesson is visible only if its unit (and its chapter, when any) is published
    select l.* from public.course_lessons l
    join units u on u.id = l.unit_id and u.subject_id = l.subject_id
    left join chapters c on c.id = l.chapter_id
    where l.is_published = true and (l.chapter_id is null or c.id is not null)
  ),
  pdfs as (
    select p.* from public.lesson_pdfs p
    join lessons l on l.id = p.lesson_id and l.subject_id = p.subject_id
    where p.is_published = true
  ),
  qfiles as (
    select q.* from public.question_files q
    join owned o on o.id = q.subject_id
    where q.is_published = true
  )
  select jsonb_build_object(
    'term_id', v_term,
    'subjects', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', o.id, 'name', o.name, 'academic_year', o.academic_year, 'semester', o.semester,
        'price_points', o.price_points, 'description', coalesce(o.description, ''),
        'is_published', o.is_published, 'created_at', o.created_at)
        order by o.academic_year, o.semester, o.name)
      from owned o), '[]'::jsonb),
    -- Every parent gets a key (empty array when no children): the app treats a key as "fully loaded"
    'units', coalesce((
      select jsonb_object_agg(o.id, coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', u.id, 'subject_id', u.subject_id, 'title', u.title, 'description', u.description,
          'order_index', u.order_index, 'is_published', u.is_published,
          'created_at', u.created_at, 'updated_at', u.updated_at, 'track', u.track)
          order by u.order_index, u.created_at)
        from units u where u.subject_id = o.id), '[]'::jsonb))
      from owned o), '{}'::jsonb),
    'chapters', coalesce((
      select jsonb_object_agg(u.id::text, coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', c.id, 'unit_id', c.unit_id, 'subject_id', c.subject_id, 'title', c.title,
          'description', c.description, 'order_index', c.order_index, 'is_published', c.is_published,
          'created_at', c.created_at, 'updated_at', c.updated_at)
          order by c.order_index, c.created_at)
        from chapters c where c.unit_id = u.id), '[]'::jsonb))
      from units u), '{}'::jsonb),
    'chapter_lessons', coalesce((
      select jsonb_object_agg(c.id::text, coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', l.id, 'unit_id', l.unit_id, 'subject_id', l.subject_id, 'chapter_id', l.chapter_id,
          'title', l.title, 'summary', l.summary, 'duration_minutes', l.duration_minutes,
          'order_index', l.order_index, 'is_published', l.is_published,
          'created_at', l.created_at, 'updated_at', l.updated_at)
          order by l.order_index, l.created_at)
        from lessons l where l.chapter_id = c.id), '[]'::jsonb))
      from chapters c), '{}'::jsonb),
    'direct_lessons', coalesce((
      select jsonb_object_agg(u.id::text, coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', l.id, 'unit_id', l.unit_id, 'subject_id', l.subject_id, 'chapter_id', l.chapter_id,
          'title', l.title, 'summary', l.summary, 'duration_minutes', l.duration_minutes,
          'order_index', l.order_index, 'is_published', l.is_published,
          'created_at', l.created_at, 'updated_at', l.updated_at)
          order by l.order_index, l.created_at)
        from lessons l where l.unit_id = u.id and l.chapter_id is null), '[]'::jsonb))
      from units u), '{}'::jsonb),
    'pdfs', coalesce((
      select jsonb_object_agg(l.id::text, coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', p.id, 'lesson_id', p.lesson_id, 'subject_id', p.subject_id, 'title', p.title,
          'file_path', p.file_path, 'file_size_bytes', p.file_size_bytes, 'mime_type', p.mime_type,
          'order_index', p.order_index, 'is_published', p.is_published,
          'created_at', p.created_at, 'updated_at', p.updated_at)
          order by p.order_index, p.created_at)
        from pdfs p where p.lesson_id = l.id), '[]'::jsonb))
      from lessons l), '{}'::jsonb),
    'question_files', coalesce((
      select jsonb_object_agg(o.id, coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', q.id, 'subject_id', q.subject_id, 'category', q.category, 'title', q.title,
          'file_path', q.file_path, 'file_size_bytes', q.file_size_bytes, 'mime_type', q.mime_type,
          'order_index', q.order_index, 'is_published', q.is_published,
          'created_at', q.created_at, 'updated_at', q.updated_at)
          order by q.category, q.order_index, q.created_at)
        from qfiles q where q.subject_id = o.id), '[]'::jsonb))
      from owned o), '{}'::jsonb)
  ) into v_result;

  return v_result;
end;
$$;


--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_username text;
  v_display  text;
  v_year     smallint;
  v_norm     text;
  v_terms    int;
begin
  v_norm := public.normalize_gmail(new.email);
  if v_norm is null then
    raise exception 'EMAIL_NOT_GMAIL' using errcode = '23514';
  end if;
  if exists (select 1 from public.gmail_identities where normalized_email = v_norm) then
    raise exception 'EMAIL_ALREADY_USED' using errcode = '23505';
  end if;
  v_username := lower(coalesce(nullif(new.raw_user_meta_data->>'username',''),
                'student_' || left(replace(new.id::text,'-',''),22)));
  if v_username !~ '^[a-z0-9_]{3,30}$' then
    raise exception 'USERNAME_INVALID' using errcode = '23514';
  end if;
  if exists (select 1 from public.profiles where lower(username) = v_username) then
    raise exception 'USERNAME_ALREADY_EXISTS' using errcode = '23505';
  end if;
  begin
    v_year := (new.raw_user_meta_data->>'academic_year')::smallint;
  exception when others then v_year := null; end;
  if v_year is null or v_year not between 1 and 5 then
    raise exception 'ACADEMIC_YEAR_REQUIRED' using errcode = '23514';
  end if;
  begin
    v_terms := (new.raw_user_meta_data->>'terms_version')::int;
  exception when others then v_terms := null; end;
  if v_terms is null then
    raise exception 'TERMS_NOT_ACCEPTED' using errcode = '23514';
  end if;
  if v_terms <> public.current_terms_version() then
    raise exception 'TERMS_VERSION_OUTDATED' using errcode = '23514';
  end if;
  v_display := coalesce(nullif(new.raw_user_meta_data->>'display_name',''), v_username);
  insert into public.profiles (id, username, display_name, role, academic_year,
                               terms_version, terms_accepted_at)
  values (new.id, v_username, v_display, 'student', v_year, v_terms, now());
  insert into public.gmail_identities (user_id, normalized_email) values (new.id, v_norm);
  return new;
end $_$;


--
-- Name: has_subject_access(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.has_subject_access(p_subject_id text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.is_admin() or exists (
    select 1
    from public.subject_purchases sp
    join public.subjects s on s.id = sp.subject_id and s.is_published = true
    join public.terms t on t.id = sp.term_id and t.starts_at <= now() and now() < t.ends_at
    join public.profiles p on p.id = sp.user_id and p.deleted_at is null and not p.is_disabled
    where sp.user_id = (select auth.uid()) and sp.subject_id = p_subject_id
      and sp.revoked_at is null);
$$;


--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.profiles
        WHERE id = (SELECT auth.uid())
          AND role = 'admin'
    );
$$;


--
-- Name: log_admin_event(text, uuid, text, uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.log_admin_event(p_event text, p_target_user uuid, p_target_subject text, p_term uuid, p_details jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into public.admin_audit_log
    (admin_id, admin_username_snapshot, event_type, target_user_id, target_subject_id, term_id, details)
  select auth.uid(), p.username, p_event, p_target_user, p_target_subject, p_term,
         coalesce(p_details, '{}'::jsonb)
  from public.profiles p where p.id = auth.uid();
end $$;


--
-- Name: normalize_gmail(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.normalize_gmail(p_email text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case
    when lower(split_part(btrim(p_email),'@',2)) in ('gmail.com','googlemail.com')
    then replace(split_part(split_part(lower(btrim(p_email)),'@',1),'+',1),'.','') || '@gmail.com'
    else null end;
$$;


--
-- Name: purchase_subject(text, integer, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.purchase_subject(p_subject_id text, p_displayed_price integer, p_displayed_term_id uuid, p_idempotency_key uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
  v_p record; v_w record; v_term record; v_subj record; v_exist record;
  v_prev_term uuid; v_setting int;
  v_orig int; v_pct int := 0; v_paid int; v_before int; v_after int;
  v_tx uuid; v_purchase uuid;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if p_subject_id is null or p_idempotency_key is null or p_displayed_term_id is null
     or p_displayed_price is null or p_displayed_price < 0 then
    raise exception 'INVALID_INPUT';
  end if;

  select id, username, display_name, role, is_disabled, deleted_at into v_p
    from public.profiles where id = v_uid;
  if not found or v_p.deleted_at is not null then raise exception 'ACCOUNT_UNAVAILABLE'; end if;
  if v_p.is_disabled then raise exception 'ACCOUNT_DISABLED'; end if;
  if v_p.role <> 'student' then raise exception 'STUDENTS_ONLY'; end if;

  -- wallet lock: serializes all purchases of this student
  select * into v_w from public.wallets where user_id = v_uid for update;
  if not found then raise exception 'WALLET_NOT_FOUND'; end if;

  -- idempotent replay
  select * into v_exist from public.subject_purchases
   where user_id = v_uid and idempotency_key = p_idempotency_key;
  if found then
    if v_exist.subject_id <> p_subject_id or v_exist.term_id <> p_displayed_term_id then
      raise exception 'IDEMPOTENCY_KEY_REUSED';
    end if;
    return jsonb_build_object(
      'success', true, 'replayed', true, 'purchase_id', v_exist.id,
      'subject_id', v_exist.subject_id, 'term_id', v_exist.term_id,
      'original_price', v_exist.original_price, 'discount_percent', v_exist.discount_percent,
      'price_paid', v_exist.price_paid,
      'balance_after', coalesce(
        (select balance_after from public.point_transactions where id = v_exist.point_transaction_id),
        v_w.balance));
  end if;

  -- current term from server time
  select * into v_term from public.terms where starts_at <= now() and now() < ends_at limit 1;
  if not found then raise exception 'NO_CURRENT_TERM'; end if;
  if v_term.id <> p_displayed_term_id then
    return jsonb_build_object('success', false, 'error', 'TERM_CHANGED',
      'term_id', v_term.id, 'term_name', v_term.name, 'term_ends_at', v_term.ends_at);
  end if;

  select * into v_subj from public.subjects where id = p_subject_id and is_published = true;
  if not found then raise exception 'SUBJECT_NOT_AVAILABLE'; end if;
  if exists (select 1 from public.subject_purchases
              where user_id = v_uid and subject_id = p_subject_id and term_id = v_term.id
                and revoked_at is null) then
    raise exception 'ALREADY_OWNED';
  end if;

  -- price and one-time repurchase discount (ceil)
  select repurchase_discount_percent into v_setting from public.platform_settings where id = 1;
  v_orig := v_subj.price_points;
  v_paid := v_orig;
  if v_orig > 0 then
    select t.id into v_prev_term from public.terms t
     where t.starts_at < v_term.starts_at order by t.starts_at desc limit 1;
    if v_prev_term is not null and exists (
         select 1 from public.subject_purchases sp
          where sp.user_id = v_uid and sp.subject_id = p_subject_id and sp.term_id = v_prev_term
            and sp.revoked_at is null
            and sp.source = 'purchase' and sp.original_price > 0 and sp.price_paid = sp.original_price) then
      v_pct  := coalesce(v_setting, 0);
      v_paid := (v_orig * (100 - v_pct) + 99) / 100;
      if v_paid >= v_orig then v_pct := 0; v_paid := v_orig; end if;
    end if;
  end if;

  -- price shown to the student must match
  if p_displayed_price <> v_paid then
    return jsonb_build_object('success', false, 'error', 'PRICE_CHANGED',
      'original_price', v_orig, 'discount_percent', v_pct, 'price', v_paid, 'term_id', v_term.id);
  end if;

  if v_w.balance < v_paid then raise exception 'INSUFFICIENT_POINTS'; end if;
  v_before := v_w.balance;
  v_after  := v_before - v_paid;

  if v_paid > 0 then
    update public.wallets set balance = v_after, updated_at = now() where user_id = v_uid;
    insert into public.point_transactions (
      user_id, username_snapshot, display_name_snapshot, transaction_type, reason,
      points_delta, balance_before, balance_after, created_by, idempotency_key, request_payload)
    values (
      v_uid, v_p.username, v_p.display_name, 'DEDUCT', 'SUBJECT_PURCHASE',
      -v_paid, v_before, v_after, null, gen_random_uuid(),
      jsonb_build_object('subject_id', p_subject_id, 'term_id', v_term.id,
        'original_price', v_orig, 'discount_percent', v_pct, 'price_paid', v_paid))
    returning id into v_tx;
  end if;

  begin
    insert into public.subject_purchases (
      user_id, subject_id, term_id, source, original_price, discount_percent, price_paid,
      idempotency_key, point_transaction_id, username_snapshot, subject_name_snapshot)
    values (
      v_uid, p_subject_id, v_term.id, 'purchase', v_orig, v_pct, v_paid,
      p_idempotency_key, v_tx, v_p.username, v_subj.name)
    returning id into v_purchase;
  exception when unique_violation then
    raise exception 'ALREADY_OWNED';
  end;

  return jsonb_build_object(
    'success', true, 'replayed', false, 'purchase_id', v_purchase,
    'subject_id', p_subject_id, 'term_id', v_term.id,
    'original_price', v_orig, 'discount_percent', v_pct, 'price_paid', v_paid,
    'balance_before', v_before, 'balance_after', v_after);
end $$;


--
-- Name: register_device(text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.register_device(p_install_id text, p_android_id text, p_device_model text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_uid uuid := auth.uid(); v_role text; v_dev record;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if p_install_id is null or length(btrim(p_install_id)) < 8 or length(p_install_id) > 100 then
    raise exception 'INVALID_INSTALL_ID';
  end if;
  select role into v_role from public.profiles
   where id = v_uid and deleted_at is null and not is_disabled;
  if not found then raise exception 'ACCOUNT_UNAVAILABLE'; end if;
  if v_role <> 'student' then return 'ADMIN_EXEMPT'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_uid::text, 1));
  select * into v_dev from public.user_devices where user_id = v_uid;
  if not found then
    insert into public.user_devices (user_id, install_id, android_id, device_model)
    values (v_uid, btrim(p_install_id), nullif(btrim(p_android_id),''), left(p_device_model, 100));
    return 'BOUND';
  end if;
  if v_dev.install_id = btrim(p_install_id) then return 'ALREADY_BOUND'; end if;
  if p_android_id is not null and v_dev.android_id is not null
     and v_dev.android_id = btrim(p_android_id) then
    update public.user_devices
       set install_id = btrim(p_install_id), device_model = left(p_device_model, 100)
     where user_id = v_uid;
    return 'REBOUND_SAME_DEVICE';
  end if;
  return 'DEVICE_MISMATCH';
end $$;


--
-- Name: rls_auto_enable(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rls_auto_enable() RETURNS event_trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
DECLARE
  cmd record;
  tbl name;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        SELECT c.relname INTO tbl FROM pg_catalog.pg_class c WHERE c.oid = cmd.objid;
        EXECUTE format('alter table if exists %I.%I enable row level security', cmd.schema_name, tbl);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$$;


--
-- Name: transfer_device(text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.transfer_device(p_install_id text, p_android_id text, p_device_model text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := auth.uid(); v_role text; v_dev record; v_cool int;
  v_otp_ok boolean; v_sid uuid;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if p_install_id is null or length(btrim(p_install_id)) < 8 or length(p_install_id) > 100 then
    raise exception 'INVALID_INSTALL_ID';
  end if;
  select role into v_role from public.profiles
   where id = v_uid and deleted_at is null and not is_disabled;
  if not found then raise exception 'ACCOUNT_UNAVAILABLE'; end if;
  if v_role <> 'student' then return 'ADMIN_EXEMPT'; end if;

  -- التحقق من OTP حديث (آخر 10 دقائق) عبر claim الطرق في JWT
  v_otp_ok := exists (
    select 1 from jsonb_array_elements(coalesce(auth.jwt() -> 'amr', '[]'::jsonb)) a
     where a ->> 'method' = 'otp'
       and to_timestamp((a ->> 'timestamp')::bigint) > now() - interval '10 minutes');
  if not v_otp_ok then raise exception 'OTP_REQUIRED'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_uid::text, 1));
  select device_transfer_cooldown_days into v_cool from public.platform_settings where id = 1;
  select * into v_dev from public.user_devices where user_id = v_uid;

  if not found then
    insert into public.user_devices (user_id, install_id, android_id, device_model)
    values (v_uid, btrim(p_install_id), nullif(btrim(p_android_id),''), left(p_device_model, 100));
    return 'BOUND';
  end if;
  if v_dev.install_id = btrim(p_install_id) then return 'ALREADY_BOUND'; end if;

  if v_dev.last_transfer_at is not null
     and v_dev.last_transfer_at > now() - make_interval(days => v_cool) then
    raise exception 'TRANSFER_COOLDOWN';
  end if;

  update public.user_devices
     set install_id = btrim(p_install_id), android_id = nullif(btrim(p_android_id),''),
         device_model = left(p_device_model, 100), bound_at = now(),
         last_transfer_at = now(), transfer_count = transfer_count + 1
   where user_id = v_uid;

  v_sid := nullif(auth.jwt() ->> 'session_id', '')::uuid;
  if v_sid is not null then
    delete from auth.sessions where user_id = v_uid and id <> v_sid;
  end if;
  return 'TRANSFERRED';
end $$;


--
-- Name: update_my_academic_year(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_my_academic_year(p_year integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if auth.uid() is null then raise exception 'NOT_AUTHENTICATED'; end if;
  if p_year is null or p_year not between 1 and 5 then raise exception 'INVALID_YEAR'; end if;
  update public.profiles set academic_year = p_year, updated_at = now()
   where id = auth.uid() and role = 'student';
end $$;


--
-- Name: verify_session(text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.verify_session(p_install_id text, p_app_version_code integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := auth.uid(); v_p record; v_s record; v_dev record; v_term record;
  v_term_json jsonb := null;
begin
  if v_uid is null then raise exception 'NOT_AUTHENTICATED'; end if;

  select id, role, is_disabled, disabled_reason, deleted_at, last_seen_at
    into v_p from public.profiles where id = v_uid;
  if not found or v_p.deleted_at is not null then
    return jsonb_build_object('status', 'ACCOUNT_NOT_FOUND', 'server_now', now());
  end if;
  if v_p.is_disabled then
    return jsonb_build_object('status', 'DISABLED', 'reason', v_p.disabled_reason, 'server_now', now());
  end if;

  select * into v_s from public.platform_settings where id = 1;
  if p_app_version_code is null or p_app_version_code < v_s.min_version_code then
    return jsonb_build_object('status', 'UPDATE_REQUIRED', 'server_now', now(),
                              'apk_download_url', v_s.apk_download_url);
  end if;

  if v_p.role = 'student' then
    select * into v_dev from public.user_devices where user_id = v_uid;
    if not found then
      return jsonb_build_object('status', 'DEVICE_NOT_BOUND', 'server_now', now());
    end if;
    if v_dev.install_id <> btrim(coalesce(p_install_id, '')) then
      return jsonb_build_object('status', 'DEVICE_MISMATCH', 'server_now', now());
    end if;
  end if;

  begin perform public.ensure_next_term(); exception when others then null; end;

  select * into v_term from public.terms where starts_at <= now() and now() < ends_at limit 1;
  if found then
    v_term_json := jsonb_build_object('id', v_term.id, 'name', v_term.name,
      'starts_at', v_term.starts_at, 'ends_at', v_term.ends_at,
      'end_confirmed', v_term.end_confirmed);
  end if;

  if v_p.last_seen_at is null or v_p.last_seen_at < now() - interval '1 day' then
    update public.profiles set last_seen_at = now() where id = v_uid;
  end if;

  return jsonb_build_object(
    'status', 'OK',
    'server_now', now(),
    'role', v_p.role,
    'term', v_term_json,
    'offline_grace_days', v_s.offline_grace_days,
    'term_end_warning_days', v_s.term_end_warning_days,
    'recommended_update', p_app_version_code < v_s.recommended_version_code,
    'apk_download_url', v_s.apk_download_url);
end $$;


--
-- Name: academic_years; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.academic_years (
    id smallint NOT NULL,
    name text NOT NULL,
    CONSTRAINT academic_years_id_check CHECK (((id >= 1) AND (id <= 5)))
);


--
-- Name: admin_audit_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.admin_audit_log (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    admin_id uuid NOT NULL,
    admin_username_snapshot text,
    event_type text NOT NULL,
    target_user_id uuid,
    target_subject_id text,
    term_id uuid,
    details jsonb DEFAULT '{}'::jsonb NOT NULL
);


--
-- Name: course_chapters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.course_chapters (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    unit_id uuid NOT NULL,
    subject_id text NOT NULL,
    title text NOT NULL,
    description text,
    order_index integer DEFAULT 0 NOT NULL,
    is_published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT course_chapters_order_index_check CHECK ((order_index >= 0)),
    CONSTRAINT course_chapters_title_check CHECK ((length(TRIM(BOTH FROM title)) > 0))
);


--
-- Name: course_lessons; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.course_lessons (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    unit_id uuid NOT NULL,
    subject_id text NOT NULL,
    chapter_id uuid,
    title text NOT NULL,
    summary text,
    duration_minutes integer,
    order_index integer DEFAULT 0 NOT NULL,
    is_published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT course_lessons_duration_minutes_check CHECK (((duration_minutes IS NULL) OR (duration_minutes > 0))),
    CONSTRAINT course_lessons_order_index_check CHECK ((order_index >= 0)),
    CONSTRAINT course_lessons_title_check CHECK ((length(TRIM(BOTH FROM title)) > 0))
);


--
-- Name: course_units; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.course_units (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    subject_id text NOT NULL,
    title text NOT NULL,
    description text,
    order_index integer DEFAULT 0 NOT NULL,
    is_published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    track text DEFAULT 'theory'::text NOT NULL,
    CONSTRAINT course_units_order_index_check CHECK ((order_index >= 0)),
    CONSTRAINT course_units_title_check CHECK ((length(TRIM(BOTH FROM title)) > 0)),
    CONSTRAINT course_units_track_check CHECK ((track = ANY (ARRAY['theory'::text, 'practical'::text])))
);


--
-- Name: exam_questions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exam_questions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    exam_paper_id uuid NOT NULL,
    question_number integer NOT NULL,
    question_text text NOT NULL,
    options jsonb NOT NULL,
    correct_option_index integer NOT NULL,
    explanation text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT exam_questions_check CHECK (((correct_option_index >= 0) AND (correct_option_index < jsonb_array_length(options)))),
    CONSTRAINT exam_questions_options_check CHECK (
CASE
    WHEN (jsonb_typeof(options) = 'array'::text) THEN (jsonb_array_length(options) >= 2)
    ELSE false
END),
    CONSTRAINT exam_questions_question_number_check CHECK ((question_number > 0)),
    CONSTRAINT exam_questions_question_text_check CHECK ((length(TRIM(BOTH FROM question_text)) > 0))
);


--
-- Name: gmail_identities; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.gmail_identities (
    user_id uuid NOT NULL,
    normalized_email text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: lesson_pdfs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lesson_pdfs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    lesson_id uuid NOT NULL,
    subject_id text NOT NULL,
    title text NOT NULL,
    file_path text NOT NULL,
    file_size_bytes bigint,
    mime_type text DEFAULT 'application/pdf'::text NOT NULL,
    order_index integer DEFAULT 0 NOT NULL,
    is_published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT lesson_pdfs_file_size_bytes_check CHECK (((file_size_bytes IS NULL) OR (file_size_bytes > 0))),
    CONSTRAINT lesson_pdfs_mime_type_check CHECK ((mime_type = 'application/pdf'::text)),
    CONSTRAINT lesson_pdfs_order_index_check CHECK ((order_index >= 0)),
    CONSTRAINT lesson_pdfs_title_check CHECK ((length(TRIM(BOTH FROM title)) > 0))
);


--
-- Name: lesson_progress; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lesson_progress (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    lesson_id uuid NOT NULL,
    is_completed boolean DEFAULT false NOT NULL,
    completed_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: past_exam_papers; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.past_exam_papers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    subject_id text NOT NULL,
    title text NOT NULL,
    academic_year_label text,
    duration_minutes integer,
    is_published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT past_exam_papers_duration_minutes_check CHECK (((duration_minutes IS NULL) OR (duration_minutes > 0))),
    CONSTRAINT past_exam_papers_title_check CHECK ((length(TRIM(BOTH FROM title)) > 0))
);


--
-- Name: platform_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.platform_settings (
    id smallint DEFAULT 1 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    default_points_quantity integer,
    default_points_price numeric(12,2),
    default_points_currency text DEFAULT 'SYP'::text NOT NULL,
    telegram_bot_username text,
    repurchase_discount_percent integer DEFAULT 25 NOT NULL,
    term_end_warning_days integer DEFAULT 15 NOT NULL,
    term_min_notice_days integer DEFAULT 7 NOT NULL,
    offline_grace_days integer DEFAULT 7 NOT NULL,
    device_transfer_cooldown_days integer DEFAULT 30 NOT NULL,
    daily_public_notifications_limit integer DEFAULT 10 NOT NULL,
    min_version_code integer DEFAULT 1 NOT NULL,
    recommended_version_code integer DEFAULT 1 NOT NULL,
    apk_download_url text,
    CONSTRAINT platform_settings_daily_public_notifications_limit_check CHECK (((daily_public_notifications_limit >= 1) AND (daily_public_notifications_limit <= 100))),
    CONSTRAINT platform_settings_device_transfer_cooldown_days_check CHECK (((device_transfer_cooldown_days >= 0) AND (device_transfer_cooldown_days <= 365))),
    CONSTRAINT platform_settings_id_check CHECK ((id = 1)),
    CONSTRAINT platform_settings_min_version_code_check CHECK ((min_version_code >= 1)),
    CONSTRAINT platform_settings_offline_grace_days_check CHECK (((offline_grace_days >= 1) AND (offline_grace_days <= 30))),
    CONSTRAINT platform_settings_points_currency_syp_check CHECK ((default_points_currency = 'SYP'::text)),
    CONSTRAINT platform_settings_points_pair_check CHECK ((((default_points_quantity IS NULL) AND (default_points_price IS NULL)) OR ((default_points_quantity IS NOT NULL) AND (default_points_price IS NOT NULL)))),
    CONSTRAINT platform_settings_points_price_check CHECK (((default_points_price IS NULL) OR (default_points_price >= (0)::numeric))),
    CONSTRAINT platform_settings_points_quantity_check CHECK (((default_points_quantity IS NULL) OR (default_points_quantity > 0))),
    CONSTRAINT platform_settings_recommended_version_code_check CHECK ((recommended_version_code >= 1)),
    CONSTRAINT platform_settings_repurchase_discount_percent_check CHECK (((repurchase_discount_percent >= 0) AND (repurchase_discount_percent <= 90))),
    CONSTRAINT platform_settings_telegram_username_check CHECK (((telegram_bot_username IS NULL) OR (telegram_bot_username ~ '^[A-Za-z0-9_]{5,32}$'::text))),
    CONSTRAINT platform_settings_term_end_warning_days_check CHECK (((term_end_warning_days >= 1) AND (term_end_warning_days <= 60))),
    CONSTRAINT platform_settings_term_min_notice_days_check CHECK (((term_min_notice_days >= 0) AND (term_min_notice_days <= 60)))
);


--
-- Name: point_packages; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.point_packages (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    points integer NOT NULL,
    price numeric(12,2) NOT NULL,
    currency text NOT NULL,
    order_index integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT point_packages_currency_syp_check CHECK ((currency = 'SYP'::text)),
    CONSTRAINT point_packages_name_check CHECK (((length(TRIM(BOTH FROM name)) >= 1) AND (length(TRIM(BOTH FROM name)) <= 100))),
    CONSTRAINT point_packages_points_check CHECK ((points > 0)),
    CONSTRAINT point_packages_price_check CHECK ((price >= (0)::numeric))
);


--
-- Name: point_transactions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.point_transactions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    username_snapshot text,
    display_name_snapshot text,
    transaction_type text NOT NULL,
    reason text NOT NULL,
    points_delta integer NOT NULL,
    balance_before integer NOT NULL,
    balance_after integer NOT NULL,
    package_id uuid,
    package_name_snapshot text,
    package_points_snapshot integer,
    package_price_snapshot numeric(12,2),
    currency_snapshot text,
    notes text,
    created_by uuid,
    idempotency_key uuid NOT NULL,
    request_payload jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    related_transaction_id uuid,
    received_amount numeric(14,2),
    received_currency text,
    CONSTRAINT point_transaction_balance_check CHECK ((balance_after = (balance_before + points_delta))),
    CONSTRAINT point_transaction_package_check CHECK ((((package_id IS NULL) AND (package_name_snapshot IS NULL) AND (package_points_snapshot IS NULL) AND (package_price_snapshot IS NULL) AND (currency_snapshot IS NULL)) OR ((package_id IS NOT NULL) AND (package_name_snapshot IS NOT NULL) AND (package_points_snapshot IS NOT NULL) AND (package_price_snapshot IS NOT NULL) AND (currency_snapshot = ANY (ARRAY['SYP'::text, 'USD'::text]))))),
    CONSTRAINT point_transaction_type_check CHECK ((((transaction_type = 'ADD'::text) AND (points_delta > 0)) OR ((transaction_type = 'DEDUCT'::text) AND (points_delta < 0)))),
    CONSTRAINT point_transactions_balance_after_check CHECK ((balance_after >= 0)),
    CONSTRAINT point_transactions_balance_before_check CHECK ((balance_before >= 0)),
    CONSTRAINT point_transactions_manual_check CHECK (((reason <> 'MANUAL_RECHARGE'::text) OR ((package_id IS NULL) AND (received_amount IS NOT NULL) AND (notes IS NOT NULL)))),
    CONSTRAINT point_transactions_points_delta_check CHECK ((points_delta <> 0)),
    CONSTRAINT point_transactions_reason_check CHECK ((((transaction_type = 'ADD'::text) AND (reason = ANY (ARRAY['PACKAGE_RECHARGE'::text, 'MANUAL_RECHARGE'::text, 'REFUND'::text]))) OR ((transaction_type = 'DEDUCT'::text) AND (reason = ANY (ARRAY['SUBJECT_PURCHASE'::text, 'MISTAKEN_POINTS_REVERSAL'::text]))))),
    CONSTRAINT point_transactions_received_syp_check CHECK ((((received_amount IS NULL) AND (received_currency IS NULL)) OR ((received_amount > (0)::numeric) AND (received_amount < ('1000000000000'::bigint)::numeric) AND (received_currency = 'SYP'::text) AND (received_amount = trunc(received_amount))))),
    CONSTRAINT point_transactions_refund_link_check CHECK (((reason = 'REFUND'::text) = (related_transaction_id IS NOT NULL))),
    CONSTRAINT point_transactions_transaction_type_check CHECK ((transaction_type = ANY (ARRAY['ADD'::text, 'DEDUCT'::text])))
);


--
-- Name: profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.profiles (
    id uuid NOT NULL,
    username text NOT NULL,
    display_name text NOT NULL,
    academic_year smallint,
    semester smallint,
    role text DEFAULT 'student'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    last_seen_at timestamp with time zone,
    deleted_at timestamp with time zone,
    is_disabled boolean DEFAULT false NOT NULL,
    disabled_reason text,
    is_test boolean DEFAULT false NOT NULL,
    terms_version integer,
    terms_accepted_at timestamp with time zone,
    CONSTRAINT display_name_not_empty CHECK (((length(TRIM(BOTH FROM display_name)) >= 1) AND (length(TRIM(BOTH FROM display_name)) <= 100))),
    CONSTRAINT profiles_role_check CHECK ((role = ANY (ARRAY['student'::text, 'admin'::text]))),
    CONSTRAINT profiles_student_year_check CHECK (((role = 'admin'::text) OR ((academic_year >= 1) AND (academic_year <= 5)))),
    CONSTRAINT username_format_check CHECK ((username ~ '^[a-zA-Z0-9_]{3,30}$'::text))
);


--
-- Name: question_files; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.question_files (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    subject_id text NOT NULL,
    category text NOT NULL,
    title text NOT NULL,
    file_path text NOT NULL,
    file_size_bytes bigint,
    mime_type text DEFAULT 'application/pdf'::text NOT NULL,
    order_index integer DEFAULT 0 NOT NULL,
    is_published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT question_files_category_check CHECK ((category = ANY (ARRAY['past_exams'::text, 'unasked'::text]))),
    CONSTRAINT question_files_file_path_check CHECK ((length(TRIM(BOTH FROM file_path)) > 0)),
    CONSTRAINT question_files_file_size_bytes_check CHECK (((file_size_bytes IS NULL) OR (file_size_bytes > 0))),
    CONSTRAINT question_files_mime_type_check CHECK ((mime_type = 'application/pdf'::text)),
    CONSTRAINT question_files_order_index_check CHECK ((order_index >= 0)),
    CONSTRAINT question_files_title_check CHECK ((length(TRIM(BOTH FROM title)) > 0))
);


--
-- Name: semesters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.semesters (
    id smallint NOT NULL,
    name text NOT NULL,
    CONSTRAINT semesters_id_check CHECK ((id = ANY (ARRAY[1, 2])))
);


--
-- Name: subject_purchases; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.subject_purchases (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    subject_id text NOT NULL,
    term_id uuid NOT NULL,
    source text NOT NULL,
    original_price integer NOT NULL,
    discount_percent integer DEFAULT 0 NOT NULL,
    price_paid integer NOT NULL,
    idempotency_key uuid,
    point_transaction_id uuid,
    granted_by uuid,
    grant_reason text,
    username_snapshot text NOT NULL,
    subject_name_snapshot text NOT NULL,
    purchased_at timestamp with time zone DEFAULT now() NOT NULL,
    revoked_at timestamp with time zone,
    revoked_by uuid,
    refund_transaction_id uuid,
    CONSTRAINT subject_purchases_discount_percent_check CHECK (((discount_percent >= 0) AND (discount_percent <= 90))),
    CONSTRAINT subject_purchases_ledger_link CHECK (((price_paid > 0) = (point_transaction_id IS NOT NULL))),
    CONSTRAINT subject_purchases_original_price_check CHECK ((original_price >= 0)),
    CONSTRAINT subject_purchases_price_paid_check CHECK ((price_paid >= 0)),
    CONSTRAINT subject_purchases_revocation_check CHECK ((((revoked_at IS NULL) = (refund_transaction_id IS NULL)) AND ((revoked_at IS NULL) = (revoked_by IS NULL)))),
    CONSTRAINT subject_purchases_source_check CHECK ((source = ANY (ARRAY['purchase'::text, 'admin_grant'::text]))),
    CONSTRAINT subject_purchases_source_rules CHECK ((((source = 'purchase'::text) AND (granted_by IS NULL) AND (grant_reason IS NULL) AND (((discount_percent = 0) AND (price_paid = original_price)) OR ((discount_percent > 0) AND (price_paid < original_price)))) OR ((source = 'admin_grant'::text) AND (granted_by IS NOT NULL) AND (NULLIF(btrim(grant_reason), ''::text) IS NOT NULL) AND (price_paid = 0) AND (discount_percent = 0))))
);


--
-- Name: subjects; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.subjects (
    id text NOT NULL,
    name text NOT NULL,
    academic_year smallint NOT NULL,
    semester smallint NOT NULL,
    price_points integer DEFAULT 0 NOT NULL,
    description text,
    is_published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT subjects_price_points_check CHECK ((price_points >= 0))
);


--
-- Name: unasked_questions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.unasked_questions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    subject_id text NOT NULL,
    unit_id uuid,
    chapter_id uuid,
    title text,
    question_text text NOT NULL,
    options jsonb NOT NULL,
    correct_option_index integer NOT NULL,
    explanation text,
    priority text DEFAULT 'normal'::text NOT NULL,
    is_published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT unasked_questions_check CHECK (((correct_option_index >= 0) AND (correct_option_index < jsonb_array_length(options)))),
    CONSTRAINT unasked_questions_options_check CHECK (
CASE
    WHEN (jsonb_typeof(options) = 'array'::text) THEN (jsonb_array_length(options) >= 2)
    ELSE false
END),
    CONSTRAINT unasked_questions_priority_check CHECK ((priority = ANY (ARRAY['low'::text, 'normal'::text, 'high'::text]))),
    CONSTRAINT unasked_questions_question_text_check CHECK ((length(TRIM(BOTH FROM question_text)) > 0))
);


--
-- Name: user_devices; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_devices (
    user_id uuid NOT NULL,
    install_id text NOT NULL,
    android_id text,
    device_model text,
    bound_at timestamp with time zone DEFAULT now() NOT NULL,
    last_transfer_at timestamp with time zone,
    transfer_count integer DEFAULT 0 NOT NULL
);


--
-- Name: wallets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.wallets (
    user_id uuid NOT NULL,
    balance integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT wallets_balance_check CHECK ((balance >= 0))
);


--
-- Name: academic_years academic_years_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.academic_years
    ADD CONSTRAINT academic_years_name_key UNIQUE (name);


--
-- Name: academic_years academic_years_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.academic_years
    ADD CONSTRAINT academic_years_pkey PRIMARY KEY (id);


--
-- Name: admin_audit_log admin_audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.admin_audit_log
    ADD CONSTRAINT admin_audit_log_pkey PRIMARY KEY (id);


--
-- Name: course_chapters course_chapters_id_unit_id_subject_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_chapters
    ADD CONSTRAINT course_chapters_id_unit_id_subject_id_key UNIQUE (id, unit_id, subject_id);


--
-- Name: course_chapters course_chapters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_chapters
    ADD CONSTRAINT course_chapters_pkey PRIMARY KEY (id);


--
-- Name: course_lessons course_lessons_id_subject_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_lessons
    ADD CONSTRAINT course_lessons_id_subject_id_key UNIQUE (id, subject_id);


--
-- Name: course_lessons course_lessons_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_lessons
    ADD CONSTRAINT course_lessons_pkey PRIMARY KEY (id);


--
-- Name: course_units course_units_id_subject_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_units
    ADD CONSTRAINT course_units_id_subject_id_key UNIQUE (id, subject_id);


--
-- Name: course_units course_units_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_units
    ADD CONSTRAINT course_units_pkey PRIMARY KEY (id);


--
-- Name: exam_questions exam_questions_exam_paper_id_question_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_questions
    ADD CONSTRAINT exam_questions_exam_paper_id_question_number_key UNIQUE (exam_paper_id, question_number);


--
-- Name: exam_questions exam_questions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_questions
    ADD CONSTRAINT exam_questions_pkey PRIMARY KEY (id);


--
-- Name: gmail_identities gmail_identities_normalized_email_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.gmail_identities
    ADD CONSTRAINT gmail_identities_normalized_email_key UNIQUE (normalized_email);


--
-- Name: gmail_identities gmail_identities_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.gmail_identities
    ADD CONSTRAINT gmail_identities_pkey PRIMARY KEY (user_id);


--
-- Name: lesson_pdfs lesson_pdfs_file_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_pdfs
    ADD CONSTRAINT lesson_pdfs_file_path_key UNIQUE (file_path);


--
-- Name: lesson_pdfs lesson_pdfs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_pdfs
    ADD CONSTRAINT lesson_pdfs_pkey PRIMARY KEY (id);


--
-- Name: lesson_progress lesson_progress_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_progress
    ADD CONSTRAINT lesson_progress_pkey PRIMARY KEY (id);


--
-- Name: lesson_progress lesson_progress_user_id_lesson_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_progress
    ADD CONSTRAINT lesson_progress_user_id_lesson_id_key UNIQUE (user_id, lesson_id);


--
-- Name: past_exam_papers past_exam_papers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.past_exam_papers
    ADD CONSTRAINT past_exam_papers_pkey PRIMARY KEY (id);


--
-- Name: platform_settings platform_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.platform_settings
    ADD CONSTRAINT platform_settings_pkey PRIMARY KEY (id);


--
-- Name: point_packages point_packages_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.point_packages
    ADD CONSTRAINT point_packages_pkey PRIMARY KEY (id);


--
-- Name: point_transactions point_transactions_idempotency_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.point_transactions
    ADD CONSTRAINT point_transactions_idempotency_key_key UNIQUE (idempotency_key);


--
-- Name: point_transactions point_transactions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.point_transactions
    ADD CONSTRAINT point_transactions_pkey PRIMARY KEY (id);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);


--
-- Name: question_files question_files_file_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_files
    ADD CONSTRAINT question_files_file_path_key UNIQUE (file_path);


--
-- Name: question_files question_files_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_files
    ADD CONSTRAINT question_files_pkey PRIMARY KEY (id);


--
-- Name: semesters semesters_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.semesters
    ADD CONSTRAINT semesters_name_key UNIQUE (name);


--
-- Name: semesters semesters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.semesters
    ADD CONSTRAINT semesters_pkey PRIMARY KEY (id);


--
-- Name: subject_purchases subject_purchases_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_pkey PRIMARY KEY (id);


--
-- Name: subject_purchases subject_purchases_point_transaction_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_point_transaction_id_key UNIQUE (point_transaction_id);


--
-- Name: subjects subjects_name_academic_year_semester_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_name_academic_year_semester_key UNIQUE (name, academic_year, semester);


--
-- Name: subjects subjects_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_pkey PRIMARY KEY (id);


--
-- Name: terms terms_no_overlap; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.terms
    ADD CONSTRAINT terms_no_overlap EXCLUDE USING gist (tstzrange(starts_at, ends_at, '[)'::text) WITH &&);


--
-- Name: terms terms_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.terms
    ADD CONSTRAINT terms_pkey PRIMARY KEY (id);


--
-- Name: terms terms_starts_unique; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.terms
    ADD CONSTRAINT terms_starts_unique UNIQUE (starts_at);


--
-- Name: unasked_questions unasked_questions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.unasked_questions
    ADD CONSTRAINT unasked_questions_pkey PRIMARY KEY (id);


--
-- Name: user_devices user_devices_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_devices
    ADD CONSTRAINT user_devices_pkey PRIMARY KEY (user_id);


--
-- Name: wallets wallets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wallets
    ADD CONSTRAINT wallets_pkey PRIMARY KEY (user_id);


--
-- Name: admin_audit_log_created_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX admin_audit_log_created_idx ON public.admin_audit_log USING btree (created_at DESC);


--
-- Name: idx_course_chapters_unit_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_course_chapters_unit_order ON public.course_chapters USING btree (unit_id, order_index);


--
-- Name: idx_course_lessons_unit_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_course_lessons_unit_order ON public.course_lessons USING btree (unit_id, order_index);


--
-- Name: idx_course_units_subject_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_course_units_subject_order ON public.course_units USING btree (subject_id, order_index);


--
-- Name: idx_course_units_subject_track_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_course_units_subject_track_order ON public.course_units USING btree (subject_id, track, order_index);


--
-- Name: idx_exam_questions_paper; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_exam_questions_paper ON public.exam_questions USING btree (exam_paper_id, question_number);


--
-- Name: idx_lesson_pdfs_lesson_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lesson_pdfs_lesson_order ON public.lesson_pdfs USING btree (lesson_id, order_index);


--
-- Name: idx_lesson_progress_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lesson_progress_user ON public.lesson_progress USING btree (user_id, lesson_id);


--
-- Name: idx_past_exam_papers_subject; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_past_exam_papers_subject ON public.past_exam_papers USING btree (subject_id, is_published);


--
-- Name: idx_question_files_subject_cat_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_question_files_subject_cat_order ON public.question_files USING btree (subject_id, category, order_index);


--
-- Name: idx_unasked_questions_subject; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_unasked_questions_subject ON public.unasked_questions USING btree (subject_id, is_published);


--
-- Name: point_transactions_created_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX point_transactions_created_idx ON public.point_transactions USING btree (created_at DESC);


--
-- Name: point_transactions_one_refund_per_tx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX point_transactions_one_refund_per_tx ON public.point_transactions USING btree (related_transaction_id) WHERE (reason = 'REFUND'::text);


--
-- Name: point_transactions_user_created_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX point_transactions_user_created_idx ON public.point_transactions USING btree (user_id, created_at DESC);


--
-- Name: profiles_username_unique_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX profiles_username_unique_idx ON public.profiles USING btree (lower(username));


--
-- Name: subject_purchases_one_active_per_term; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX subject_purchases_one_active_per_term ON public.subject_purchases USING btree (user_id, subject_id, term_id) WHERE (revoked_at IS NULL);


--
-- Name: subject_purchases_refund_tx_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX subject_purchases_refund_tx_key ON public.subject_purchases USING btree (refund_transaction_id) WHERE (refund_transaction_id IS NOT NULL);


--
-- Name: subject_purchases_term_subject_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX subject_purchases_term_subject_idx ON public.subject_purchases USING btree (term_id, subject_id);


--
-- Name: subject_purchases_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX subject_purchases_user_idx ON public.subject_purchases USING btree (user_id, purchased_at DESC);


--
-- Name: subject_purchases_user_key_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX subject_purchases_user_key_idx ON public.subject_purchases USING btree (user_id, idempotency_key) WHERE (idempotency_key IS NOT NULL);


--
-- Name: admin_audit_log audit_log_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit_log_immutable BEFORE DELETE OR UPDATE ON public.admin_audit_log FOR EACH ROW EXECUTE FUNCTION public.block_audit_mutation();


--
-- Name: profiles on_student_profile_created_wallet; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER on_student_profile_created_wallet AFTER INSERT ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.create_student_wallet();


--
-- Name: course_units trg_course_units_lock_track; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_course_units_lock_track BEFORE UPDATE ON public.course_units FOR EACH ROW EXECUTE FUNCTION public.course_units_lock_track();


--
-- Name: admin_audit_log admin_audit_log_admin_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.admin_audit_log
    ADD CONSTRAINT admin_audit_log_admin_id_fkey FOREIGN KEY (admin_id) REFERENCES public.profiles(id);


--
-- Name: course_chapters course_chapters_unit_id_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_chapters
    ADD CONSTRAINT course_chapters_unit_id_subject_id_fkey FOREIGN KEY (unit_id, subject_id) REFERENCES public.course_units(id, subject_id) ON DELETE CASCADE;


--
-- Name: course_lessons course_lessons_chapter_id_unit_id_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_lessons
    ADD CONSTRAINT course_lessons_chapter_id_unit_id_subject_id_fkey FOREIGN KEY (chapter_id, unit_id, subject_id) REFERENCES public.course_chapters(id, unit_id, subject_id) ON DELETE CASCADE;


--
-- Name: course_lessons course_lessons_unit_id_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_lessons
    ADD CONSTRAINT course_lessons_unit_id_subject_id_fkey FOREIGN KEY (unit_id, subject_id) REFERENCES public.course_units(id, subject_id) ON DELETE CASCADE;


--
-- Name: course_units course_units_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_units
    ADD CONSTRAINT course_units_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id) ON DELETE CASCADE;


--
-- Name: exam_questions exam_questions_exam_paper_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_questions
    ADD CONSTRAINT exam_questions_exam_paper_id_fkey FOREIGN KEY (exam_paper_id) REFERENCES public.past_exam_papers(id) ON DELETE CASCADE;


--
-- Name: gmail_identities gmail_identities_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.gmail_identities
    ADD CONSTRAINT gmail_identities_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: lesson_pdfs lesson_pdfs_lesson_id_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_pdfs
    ADD CONSTRAINT lesson_pdfs_lesson_id_subject_id_fkey FOREIGN KEY (lesson_id, subject_id) REFERENCES public.course_lessons(id, subject_id) ON DELETE CASCADE;


--
-- Name: lesson_progress lesson_progress_lesson_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_progress
    ADD CONSTRAINT lesson_progress_lesson_id_fkey FOREIGN KEY (lesson_id) REFERENCES public.course_lessons(id) ON DELETE CASCADE;


--
-- Name: lesson_progress lesson_progress_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lesson_progress
    ADD CONSTRAINT lesson_progress_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: past_exam_papers past_exam_papers_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.past_exam_papers
    ADD CONSTRAINT past_exam_papers_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id) ON DELETE CASCADE;


--
-- Name: platform_settings platform_settings_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.platform_settings
    ADD CONSTRAINT platform_settings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES auth.users(id);


--
-- Name: point_transactions point_transactions_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.point_transactions
    ADD CONSTRAINT point_transactions_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: point_transactions point_transactions_package_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.point_transactions
    ADD CONSTRAINT point_transactions_package_id_fkey FOREIGN KEY (package_id) REFERENCES public.point_packages(id) ON DELETE RESTRICT;


--
-- Name: point_transactions point_transactions_related_transaction_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.point_transactions
    ADD CONSTRAINT point_transactions_related_transaction_id_fkey FOREIGN KEY (related_transaction_id) REFERENCES public.point_transactions(id) ON DELETE RESTRICT;


--
-- Name: point_transactions point_transactions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.point_transactions
    ADD CONSTRAINT point_transactions_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: profiles profiles_academic_year_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_academic_year_fkey FOREIGN KEY (academic_year) REFERENCES public.academic_years(id) ON DELETE RESTRICT;


--
-- Name: profiles profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: profiles profiles_semester_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_semester_fkey FOREIGN KEY (semester) REFERENCES public.semesters(id) ON DELETE RESTRICT;


--
-- Name: question_files question_files_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.question_files
    ADD CONSTRAINT question_files_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id) ON DELETE CASCADE;


--
-- Name: subject_purchases subject_purchases_granted_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_granted_by_fkey FOREIGN KEY (granted_by) REFERENCES public.profiles(id);


--
-- Name: subject_purchases subject_purchases_point_transaction_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_point_transaction_id_fkey FOREIGN KEY (point_transaction_id) REFERENCES public.point_transactions(id) ON DELETE RESTRICT;


--
-- Name: subject_purchases subject_purchases_refund_transaction_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_refund_transaction_id_fkey FOREIGN KEY (refund_transaction_id) REFERENCES public.point_transactions(id) ON DELETE RESTRICT;


--
-- Name: subject_purchases subject_purchases_revoked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_revoked_by_fkey FOREIGN KEY (revoked_by) REFERENCES public.profiles(id);


--
-- Name: subject_purchases subject_purchases_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id) ON DELETE RESTRICT;


--
-- Name: subject_purchases subject_purchases_term_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_term_id_fkey FOREIGN KEY (term_id) REFERENCES public.terms(id) ON DELETE RESTRICT;


--
-- Name: subject_purchases subject_purchases_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subject_purchases
    ADD CONSTRAINT subject_purchases_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE RESTRICT;


--
-- Name: subjects subjects_academic_year_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_academic_year_fkey FOREIGN KEY (academic_year) REFERENCES public.academic_years(id);


--
-- Name: subjects subjects_semester_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_semester_fkey FOREIGN KEY (semester) REFERENCES public.semesters(id);


--
-- Name: terms terms_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.terms
    ADD CONSTRAINT terms_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: unasked_questions unasked_questions_chapter_id_unit_id_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.unasked_questions
    ADD CONSTRAINT unasked_questions_chapter_id_unit_id_subject_id_fkey FOREIGN KEY (chapter_id, unit_id, subject_id) REFERENCES public.course_chapters(id, unit_id, subject_id) ON DELETE CASCADE;


--
-- Name: unasked_questions unasked_questions_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.unasked_questions
    ADD CONSTRAINT unasked_questions_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id) ON DELETE CASCADE;


--
-- Name: unasked_questions unasked_questions_unit_id_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.unasked_questions
    ADD CONSTRAINT unasked_questions_unit_id_subject_id_fkey FOREIGN KEY (unit_id, subject_id) REFERENCES public.course_units(id, subject_id) ON DELETE CASCADE;


--
-- Name: user_devices user_devices_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_devices
    ADD CONSTRAINT user_devices_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id);


--
-- Name: wallets wallets_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wallets
    ADD CONSTRAINT wallets_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: subjects Admins can update subject publication status; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can update subject publication status" ON public.subjects FOR UPDATE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.profiles
  WHERE ((profiles.id = ( SELECT auth.uid() AS uid)) AND (profiles.role = 'admin'::text))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM public.profiles
  WHERE ((profiles.id = ( SELECT auth.uid() AS uid)) AND (profiles.role = 'admin'::text)))));


--
-- Name: lesson_pdfs Admins manage PDFs; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage PDFs" ON public.lesson_pdfs TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: course_chapters Admins manage chapters; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage chapters" ON public.course_chapters TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: past_exam_papers Admins manage exam papers; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage exam papers" ON public.past_exam_papers TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: exam_questions Admins manage exam questions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage exam questions" ON public.exam_questions TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: lesson_progress Admins manage lesson progress; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage lesson progress" ON public.lesson_progress TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: course_lessons Admins manage lessons; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage lessons" ON public.course_lessons TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: point_packages Admins manage point packages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage point packages" ON public.point_packages TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: question_files Admins manage question files; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage question files" ON public.question_files TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: unasked_questions Admins manage unasked questions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage unasked questions" ON public.unasked_questions TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: course_units Admins manage units; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage units" ON public.course_units TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: admin_audit_log Admins read audit log; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins read audit log" ON public.admin_audit_log FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: terms Authenticated read terms; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Authenticated read terms" ON public.terms FOR SELECT TO authenticated USING (true);


--
-- Name: academic_years Authenticated users can read academic years; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Authenticated users can read academic years" ON public.academic_years FOR SELECT TO authenticated USING (true);


--
-- Name: semesters Authenticated users can read semesters; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Authenticated users can read semesters" ON public.semesters FOR SELECT TO authenticated USING (true);


--
-- Name: platform_settings Authenticated users read platform settings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Authenticated users read platform settings" ON public.platform_settings FOR SELECT TO authenticated USING (true);


--
-- Name: course_chapters Chapters readable by entitled students; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Chapters readable by entitled students" ON public.course_chapters FOR SELECT TO authenticated USING ((public.is_admin() OR ((is_published = true) AND public.has_subject_access(subject_id) AND (EXISTS ( SELECT 1
   FROM public.course_units u
  WHERE ((u.id = course_chapters.unit_id) AND (u.subject_id = course_chapters.subject_id) AND (u.is_published = true)))))));


--
-- Name: past_exam_papers Exam papers readable by entitled students; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Exam papers readable by entitled students" ON public.past_exam_papers FOR SELECT TO authenticated USING ((public.is_admin() OR ((is_published = true) AND public.has_subject_access(subject_id))));


--
-- Name: exam_questions Exam questions readable by entitled students; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Exam questions readable by entitled students" ON public.exam_questions FOR SELECT TO authenticated USING ((public.is_admin() OR (EXISTS ( SELECT 1
   FROM public.past_exam_papers p
  WHERE ((p.id = exam_questions.exam_paper_id) AND (p.is_published = true) AND public.has_subject_access(p.subject_id))))));


--
-- Name: course_lessons Lessons readable by entitled students; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Lessons readable by entitled students" ON public.course_lessons FOR SELECT TO authenticated USING ((public.is_admin() OR ((is_published = true) AND public.has_subject_access(subject_id) AND (EXISTS ( SELECT 1
   FROM public.course_units u
  WHERE ((u.id = course_lessons.unit_id) AND (u.subject_id = course_lessons.subject_id) AND (u.is_published = true)))) AND ((chapter_id IS NULL) OR (EXISTS ( SELECT 1
   FROM public.course_chapters c
  WHERE ((c.id = course_lessons.chapter_id) AND (c.unit_id = course_lessons.unit_id) AND (c.subject_id = course_lessons.subject_id) AND (c.is_published = true))))))));


--
-- Name: lesson_pdfs PDFs readable by entitled students; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "PDFs readable by entitled students" ON public.lesson_pdfs FOR SELECT TO authenticated USING ((public.is_admin() OR ((is_published = true) AND (EXISTS ( SELECT 1
   FROM public.course_lessons l
  WHERE ((l.id = lesson_pdfs.lesson_id) AND (l.subject_id = lesson_pdfs.subject_id) AND (l.is_published = true) AND public.has_subject_access(l.subject_id) AND (EXISTS ( SELECT 1
           FROM public.course_units u
          WHERE ((u.id = l.unit_id) AND (u.subject_id = l.subject_id) AND (u.is_published = true)))) AND ((l.chapter_id IS NULL) OR (EXISTS ( SELECT 1
           FROM public.course_chapters c
          WHERE ((c.id = l.chapter_id) AND (c.unit_id = l.unit_id) AND (c.subject_id = l.subject_id) AND (c.is_published = true)))))))))));


--
-- Name: question_files Students read entitled question files; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Students read entitled question files" ON public.question_files FOR SELECT TO authenticated USING (((is_published = true) AND public.has_subject_access(subject_id)));


--
-- Name: subjects Students read published subjects and admins read all; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Students read published subjects and admins read all" ON public.subjects FOR SELECT TO authenticated USING (((is_published = true) OR (EXISTS ( SELECT 1
   FROM public.profiles
  WHERE ((profiles.id = ( SELECT auth.uid() AS uid)) AND (profiles.role = 'admin'::text))))));


--
-- Name: unasked_questions Unasked questions readable by entitled students; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Unasked questions readable by entitled students" ON public.unasked_questions FOR SELECT TO authenticated USING ((public.is_admin() OR ((is_published = true) AND public.has_subject_access(subject_id) AND ((unit_id IS NULL) OR (EXISTS ( SELECT 1
   FROM public.course_units u
  WHERE ((u.id = unasked_questions.unit_id) AND (u.subject_id = unasked_questions.subject_id) AND (u.is_published = true))))) AND ((chapter_id IS NULL) OR (EXISTS ( SELECT 1
   FROM public.course_chapters c
  WHERE ((c.id = unasked_questions.chapter_id) AND (c.unit_id = unasked_questions.unit_id) AND (c.subject_id = unasked_questions.subject_id) AND (c.is_published = true))))))));


--
-- Name: course_units Units readable by entitled students; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Units readable by entitled students" ON public.course_units FOR SELECT TO authenticated USING ((public.is_admin() OR ((is_published = true) AND public.has_subject_access(subject_id))));


--
-- Name: profiles Users can read own profile; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can read own profile" ON public.profiles FOR SELECT TO authenticated USING ((auth.uid() = id));


--
-- Name: lesson_progress Users insert own accessible lesson progress; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users insert own accessible lesson progress" ON public.lesson_progress FOR INSERT TO authenticated WITH CHECK (((user_id = ( SELECT auth.uid() AS uid)) AND (EXISTS ( SELECT 1
   FROM public.course_lessons l
  WHERE ((l.id = lesson_progress.lesson_id) AND (l.is_published = true) AND public.has_subject_access(l.subject_id))))));


--
-- Name: point_packages Users read available packages; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read available packages" ON public.point_packages FOR SELECT TO authenticated USING (((is_active = true) OR public.is_admin()));


--
-- Name: lesson_progress Users read own lesson progress; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read own lesson progress" ON public.lesson_progress FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR public.is_admin()));


--
-- Name: point_transactions Users read own point transactions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read own point transactions" ON public.point_transactions FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR public.is_admin()));


--
-- Name: subject_purchases Users read own purchases; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read own purchases" ON public.subject_purchases FOR SELECT TO authenticated USING ((((user_id = ( SELECT auth.uid() AS uid)) AND (revoked_at IS NULL)) OR public.is_admin()));


--
-- Name: wallets Users read own wallet; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read own wallet" ON public.wallets FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR public.is_admin()));


--
-- Name: lesson_progress Users update own accessible lesson progress; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users update own accessible lesson progress" ON public.lesson_progress FOR UPDATE TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) AND (EXISTS ( SELECT 1
   FROM public.course_lessons l
  WHERE ((l.id = lesson_progress.lesson_id) AND (l.is_published = true) AND public.has_subject_access(l.subject_id)))))) WITH CHECK (((user_id = ( SELECT auth.uid() AS uid)) AND (EXISTS ( SELECT 1
   FROM public.course_lessons l
  WHERE ((l.id = lesson_progress.lesson_id) AND (l.is_published = true) AND public.has_subject_access(l.subject_id))))));


--
-- Name: academic_years; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.academic_years ENABLE ROW LEVEL SECURITY;

--
-- Name: admin_audit_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.admin_audit_log ENABLE ROW LEVEL SECURITY;

--
-- Name: course_chapters; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.course_chapters ENABLE ROW LEVEL SECURITY;

--
-- Name: course_lessons; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.course_lessons ENABLE ROW LEVEL SECURITY;

--
-- Name: course_units; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.course_units ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_questions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exam_questions ENABLE ROW LEVEL SECURITY;

--
-- Name: gmail_identities; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.gmail_identities ENABLE ROW LEVEL SECURITY;

--
-- Name: lesson_pdfs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lesson_pdfs ENABLE ROW LEVEL SECURITY;

--
-- Name: lesson_progress; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lesson_progress ENABLE ROW LEVEL SECURITY;

--
-- Name: past_exam_papers; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.past_exam_papers ENABLE ROW LEVEL SECURITY;

--
-- Name: platform_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.platform_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: point_packages; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.point_packages ENABLE ROW LEVEL SECURITY;

--
-- Name: point_transactions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.point_transactions ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: question_files; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.question_files ENABLE ROW LEVEL SECURITY;

--
-- Name: semesters; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.semesters ENABLE ROW LEVEL SECURITY;

--
-- Name: subject_purchases; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.subject_purchases ENABLE ROW LEVEL SECURITY;

--
-- Name: subjects; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.subjects ENABLE ROW LEVEL SECURITY;

--
-- Name: terms; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.terms ENABLE ROW LEVEL SECURITY;

--
-- Name: unasked_questions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.unasked_questions ENABLE ROW LEVEL SECURITY;

--
-- Name: user_devices; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_devices ENABLE ROW LEVEL SECURITY;

--
-- Name: wallets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.wallets ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION admin_add_points(p_user_id uuid, p_reason text, p_points integer, p_idempotency_key uuid, p_package_id uuid, p_notes text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_add_points(p_user_id uuid, p_reason text, p_points integer, p_idempotency_key uuid, p_package_id uuid, p_notes text) FROM PUBLIC;


--
-- Name: FUNCTION admin_add_points_v2(p_user_id uuid, p_points integer, p_idempotency_key uuid, p_package_id uuid, p_notes text, p_received_amount numeric, p_received_currency text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_add_points_v2(p_user_id uuid, p_points integer, p_idempotency_key uuid, p_package_id uuid, p_notes text, p_received_amount numeric, p_received_currency text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_add_points_v2(p_user_id uuid, p_points integer, p_idempotency_key uuid, p_package_id uuid, p_notes text, p_received_amount numeric, p_received_currency text) TO authenticated;


--
-- Name: FUNCTION admin_check_wallet_integrity(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_check_wallet_integrity() FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_check_wallet_integrity() TO authenticated;


--
-- Name: FUNCTION admin_create_point_package(p_name text, p_points integer, p_price numeric, p_currency text, p_order_index integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_create_point_package(p_name text, p_points integer, p_price numeric, p_currency text, p_order_index integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_create_point_package(p_name text, p_points integer, p_price numeric, p_currency text, p_order_index integer) TO authenticated;


--
-- Name: FUNCTION admin_deduct_points(p_user_id uuid, p_reason text, p_points integer, p_idempotency_key uuid, p_notes text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_deduct_points(p_user_id uuid, p_reason text, p_points integer, p_idempotency_key uuid, p_notes text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_deduct_points(p_user_id uuid, p_reason text, p_points integer, p_idempotency_key uuid, p_notes text) TO authenticated;


--
-- Name: FUNCTION admin_delete_content(p_kind text, p_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_delete_content(p_kind text, p_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_delete_content(p_kind text, p_id uuid) TO authenticated;


--
-- Name: FUNCTION admin_delete_point_package(p_package_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_delete_point_package(p_package_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_delete_point_package(p_package_id uuid) TO authenticated;


--
-- Name: FUNCTION admin_get_audit_event_types(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_audit_event_types() FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_audit_event_types() TO authenticated;


--
-- Name: FUNCTION admin_get_audit_log(p_event_type text, p_admin_id uuid, p_target_user_id uuid, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_audit_log(p_event_type text, p_admin_id uuid, p_target_user_id uuid, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_audit_log(p_event_type text, p_admin_id uuid, p_target_user_id uuid, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer) TO authenticated;


--
-- Name: FUNCTION admin_get_point_transactions(p_user_id uuid, p_transaction_type text, p_reason text, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_point_transactions(p_user_id uuid, p_transaction_type text, p_reason text, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_point_transactions(p_user_id uuid, p_transaction_type text, p_reason text, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer) TO authenticated;


--
-- Name: FUNCTION admin_get_point_transactions_v2(p_user_id uuid, p_transaction_type text, p_reason text, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_point_transactions_v2(p_user_id uuid, p_transaction_type text, p_reason text, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_point_transactions_v2(p_user_id uuid, p_transaction_type text, p_reason text, p_date_from date, p_date_to date, p_timezone text, p_limit integer, p_offset integer) TO authenticated;


--
-- Name: FUNCTION admin_get_storage_report(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_storage_report() FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_storage_report() TO authenticated;


--
-- Name: FUNCTION admin_get_student_profile(p_user_id uuid, p_tx_limit integer, p_tx_offset integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_student_profile(p_user_id uuid, p_tx_limit integer, p_tx_offset integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_student_profile(p_user_id uuid, p_tx_limit integer, p_tx_offset integer) TO authenticated;


--
-- Name: FUNCTION admin_get_wallet_statistics(p_date_from date, p_date_to date, p_user_id uuid, p_transaction_type text, p_reason text, p_timezone text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_wallet_statistics(p_date_from date, p_date_to date, p_user_id uuid, p_transaction_type text, p_reason text, p_timezone text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_wallet_statistics(p_date_from date, p_date_to date, p_user_id uuid, p_transaction_type text, p_reason text, p_timezone text) TO authenticated;


--
-- Name: FUNCTION admin_get_wallet_statistics_v2(p_date_from date, p_date_to date, p_user_id uuid, p_transaction_type text, p_reason text, p_timezone text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_wallet_statistics_v2(p_date_from date, p_date_to date, p_user_id uuid, p_transaction_type text, p_reason text, p_timezone text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_wallet_statistics_v2(p_date_from date, p_date_to date, p_user_id uuid, p_transaction_type text, p_reason text, p_timezone text) TO authenticated;


--
-- Name: FUNCTION admin_grant_subject(p_user_id uuid, p_subject_id text, p_reason text, p_idempotency_key uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_grant_subject(p_user_id uuid, p_subject_id text, p_reason text, p_idempotency_key uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_grant_subject(p_user_id uuid, p_subject_id text, p_reason text, p_idempotency_key uuid) TO authenticated;


--
-- Name: FUNCTION admin_list_students(p_search text, p_academic_year integer, p_limit integer, p_offset integer, p_include_test boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_list_students(p_search text, p_academic_year integer, p_limit integer, p_offset integer, p_include_test boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_list_students(p_search text, p_academic_year integer, p_limit integer, p_offset integer, p_include_test boolean) TO authenticated;


--
-- Name: FUNCTION admin_refund_transaction(p_transaction_id uuid, p_notes text, p_idempotency_key uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_refund_transaction(p_transaction_id uuid, p_notes text, p_idempotency_key uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_refund_transaction(p_transaction_id uuid, p_notes text, p_idempotency_key uuid) TO authenticated;


--
-- Name: FUNCTION admin_set_disabled(p_user_id uuid, p_disabled boolean, p_reason text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_set_disabled(p_user_id uuid, p_disabled boolean, p_reason text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_set_disabled(p_user_id uuid, p_disabled boolean, p_reason text) TO authenticated;


--
-- Name: FUNCTION admin_set_point_package_active(p_package_id uuid, p_is_active boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_set_point_package_active(p_package_id uuid, p_is_active boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_set_point_package_active(p_package_id uuid, p_is_active boolean) TO authenticated;


--
-- Name: FUNCTION admin_shift_chapter_orders(p_unit_id uuid, p_from integer, p_except uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_shift_chapter_orders(p_unit_id uuid, p_from integer, p_except uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_shift_chapter_orders(p_unit_id uuid, p_from integer, p_except uuid) TO authenticated;


--
-- Name: FUNCTION admin_shift_lesson_orders(p_unit_id uuid, p_chapter_id uuid, p_from integer, p_except uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_shift_lesson_orders(p_unit_id uuid, p_chapter_id uuid, p_from integer, p_except uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_shift_lesson_orders(p_unit_id uuid, p_chapter_id uuid, p_from integer, p_except uuid) TO authenticated;


--
-- Name: FUNCTION admin_shift_lesson_pdf_orders(p_lesson_id uuid, p_from integer, p_except uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_shift_lesson_pdf_orders(p_lesson_id uuid, p_from integer, p_except uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_shift_lesson_pdf_orders(p_lesson_id uuid, p_from integer, p_except uuid) TO authenticated;


--
-- Name: FUNCTION admin_shift_question_file_orders(p_subject_id text, p_category text, p_from integer, p_except uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_shift_question_file_orders(p_subject_id text, p_category text, p_from integer, p_except uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_shift_question_file_orders(p_subject_id text, p_category text, p_from integer, p_except uuid) TO authenticated;


--
-- Name: FUNCTION admin_shift_unit_orders(p_subject_id text, p_track text, p_from integer, p_except uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_shift_unit_orders(p_subject_id text, p_track text, p_from integer, p_except uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_shift_unit_orders(p_subject_id text, p_track text, p_from integer, p_except uuid) TO authenticated;


--
-- Name: FUNCTION admin_unbind_device(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_unbind_device(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_unbind_device(p_user_id uuid) TO authenticated;


--
-- Name: FUNCTION admin_update_point_package(p_package_id uuid, p_name text, p_points integer, p_price numeric, p_currency text, p_order_index integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_update_point_package(p_package_id uuid, p_name text, p_points integer, p_price numeric, p_currency text, p_order_index integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_update_point_package(p_package_id uuid, p_name text, p_points integer, p_price numeric, p_currency text, p_order_index integer) TO authenticated;


--
-- Name: FUNCTION admin_update_points_pricing(p_quantity integer, p_price numeric, p_currency text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_update_points_pricing(p_quantity integer, p_price numeric, p_currency text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_update_points_pricing(p_quantity integer, p_price numeric, p_currency text) TO authenticated;


--
-- Name: FUNCTION admin_update_subject_price(p_subject_id text, p_price integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_update_subject_price(p_subject_id text, p_price integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_update_subject_price(p_subject_id text, p_price integer) TO authenticated;


--
-- Name: FUNCTION admin_update_telegram_settings(p_telegram_bot_username text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_update_telegram_settings(p_telegram_bot_username text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_update_telegram_settings(p_telegram_bot_username text) TO authenticated;


--
-- Name: FUNCTION admin_upsert_term(p_id uuid, p_name text, p_starts_at timestamp with time zone, p_ends_at timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_upsert_term(p_id uuid, p_name text, p_starts_at timestamp with time zone, p_ends_at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_upsert_term(p_id uuid, p_name text, p_starts_at timestamp with time zone, p_ends_at timestamp with time zone) TO authenticated;


--
-- Name: FUNCTION admin_upsert_term_v2(p_id uuid, p_name text, p_starts_at timestamp with time zone, p_ends_at timestamp with time zone, p_semester smallint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_upsert_term_v2(p_id uuid, p_name text, p_starts_at timestamp with time zone, p_ends_at timestamp with time zone, p_semester smallint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_upsert_term_v2(p_id uuid, p_name text, p_starts_at timestamp with time zone, p_ends_at timestamp with time zone, p_semester smallint) TO authenticated;


--
-- Name: FUNCTION apply_wallet_transaction(p_user_id uuid, p_transaction_type text, p_reason text, p_points integer, p_idempotency_key uuid, p_package_id uuid, p_notes text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.apply_wallet_transaction(p_user_id uuid, p_transaction_type text, p_reason text, p_points integer, p_idempotency_key uuid, p_package_id uuid, p_notes text) FROM PUBLIC;


--
-- Name: FUNCTION block_audit_mutation(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.block_audit_mutation() FROM PUBLIC;


--
-- Name: FUNCTION check_signup_availability(p_username text, p_email text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_signup_availability(p_username text, p_email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_signup_availability(p_username text, p_email text) TO anon;
GRANT ALL ON FUNCTION public.check_signup_availability(p_username text, p_email text) TO authenticated;


--
-- Name: FUNCTION cleanup_unconfirmed_accounts(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.cleanup_unconfirmed_accounts() FROM PUBLIC;


--
-- Name: FUNCTION course_units_lock_track(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.course_units_lock_track() FROM PUBLIC;


--
-- Name: FUNCTION create_student_wallet(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_student_wallet() FROM PUBLIC;


--
-- Name: TABLE terms; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.terms TO service_role;
GRANT SELECT ON TABLE public.terms TO authenticated;


--
-- Name: FUNCTION current_term(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.current_term() FROM PUBLIC;
GRANT ALL ON FUNCTION public.current_term() TO authenticated;


--
-- Name: FUNCTION current_terms_version(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.current_terms_version() FROM PUBLIC;


--
-- Name: FUNCTION ensure_next_term(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ensure_next_term() FROM PUBLIC;


--
-- Name: FUNCTION get_app_status(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_app_status() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_app_status() TO anon;
GRANT ALL ON FUNCTION public.get_app_status() TO authenticated;


--
-- Name: FUNCTION get_student_content_tree(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_student_content_tree() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_student_content_tree() TO authenticated;


--
-- Name: FUNCTION handle_new_user(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC;


--
-- Name: FUNCTION has_subject_access(p_subject_id text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.has_subject_access(p_subject_id text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.has_subject_access(p_subject_id text) TO authenticated;


--
-- Name: FUNCTION is_admin(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_admin() TO authenticated;


--
-- Name: FUNCTION log_admin_event(p_event text, p_target_user uuid, p_target_subject text, p_term uuid, p_details jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.log_admin_event(p_event text, p_target_user uuid, p_target_subject text, p_term uuid, p_details jsonb) FROM PUBLIC;


--
-- Name: FUNCTION purchase_subject(p_subject_id text, p_displayed_price integer, p_displayed_term_id uuid, p_idempotency_key uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.purchase_subject(p_subject_id text, p_displayed_price integer, p_displayed_term_id uuid, p_idempotency_key uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.purchase_subject(p_subject_id text, p_displayed_price integer, p_displayed_term_id uuid, p_idempotency_key uuid) TO authenticated;


--
-- Name: FUNCTION register_device(p_install_id text, p_android_id text, p_device_model text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.register_device(p_install_id text, p_android_id text, p_device_model text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.register_device(p_install_id text, p_android_id text, p_device_model text) TO authenticated;


--
-- Name: FUNCTION rls_auto_enable(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.rls_auto_enable() FROM PUBLIC;


--
-- Name: FUNCTION transfer_device(p_install_id text, p_android_id text, p_device_model text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.transfer_device(p_install_id text, p_android_id text, p_device_model text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.transfer_device(p_install_id text, p_android_id text, p_device_model text) TO authenticated;


--
-- Name: FUNCTION update_my_academic_year(p_year integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.update_my_academic_year(p_year integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.update_my_academic_year(p_year integer) TO authenticated;


--
-- Name: FUNCTION verify_session(p_install_id text, p_app_version_code integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.verify_session(p_install_id text, p_app_version_code integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.verify_session(p_install_id text, p_app_version_code integer) TO authenticated;


--
-- Name: TABLE academic_years; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.academic_years TO service_role;
GRANT SELECT ON TABLE public.academic_years TO authenticated;


--
-- Name: TABLE admin_audit_log; Type: ACL; Schema: public; Owner: -
--

GRANT MAINTAIN ON TABLE public.admin_audit_log TO service_role;
GRANT SELECT ON TABLE public.admin_audit_log TO authenticated;


--
-- Name: TABLE course_chapters; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.course_chapters TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.course_chapters TO service_role;


--
-- Name: TABLE course_lessons; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.course_lessons TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.course_lessons TO service_role;


--
-- Name: TABLE course_units; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.course_units TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.course_units TO service_role;


--
-- Name: TABLE exam_questions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.exam_questions TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.exam_questions TO service_role;


--
-- Name: TABLE gmail_identities; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.gmail_identities TO service_role;


--
-- Name: TABLE lesson_pdfs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lesson_pdfs TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.lesson_pdfs TO service_role;


--
-- Name: TABLE lesson_progress; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lesson_progress TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.lesson_progress TO service_role;


--
-- Name: TABLE past_exam_papers; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.past_exam_papers TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.past_exam_papers TO service_role;


--
-- Name: TABLE platform_settings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.platform_settings TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.platform_settings TO service_role;


--
-- Name: TABLE point_packages; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.point_packages TO service_role;
GRANT SELECT ON TABLE public.point_packages TO authenticated;


--
-- Name: TABLE point_transactions; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.point_transactions TO service_role;
GRANT SELECT ON TABLE public.point_transactions TO authenticated;


--
-- Name: TABLE profiles; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.profiles TO service_role;
GRANT SELECT ON TABLE public.profiles TO authenticated;


--
-- Name: TABLE question_files; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.question_files TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.question_files TO authenticated;


--
-- Name: TABLE semesters; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.semesters TO service_role;
GRANT SELECT ON TABLE public.semesters TO authenticated;


--
-- Name: TABLE subject_purchases; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.subject_purchases TO service_role;
GRANT SELECT ON TABLE public.subject_purchases TO authenticated;


--
-- Name: TABLE subjects; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.subjects TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.subjects TO service_role;


--
-- Name: COLUMN subjects.is_published; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(is_published) ON TABLE public.subjects TO authenticated;


--
-- Name: TABLE unasked_questions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.unasked_questions TO authenticated;
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.unasked_questions TO service_role;


--
-- Name: TABLE user_devices; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.user_devices TO service_role;


--
-- Name: TABLE wallets; Type: ACL; Schema: public; Owner: -
--

GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE public.wallets TO service_role;
GRANT SELECT ON TABLE public.wallets TO authenticated;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--

\unrestrict YHmjXn7rUA6G3tiu3uy9qZ5WbFS6jwYt07CZDRlCmXwO93PNXJOpVbQiWlrc3SM

