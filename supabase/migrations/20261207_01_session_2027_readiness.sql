-- ============================================================================
-- 20261207_01_session_2027_readiness.sql
--
-- MoYD 2027 Missouri Legislative Session (104th General Assembly) DB Readiness
-- Covers Milestone 1 features F1–F5 on project faajpcarasilbfndzkmd:
--   F1: Parameterize sync RPCs with p_session DEFAULT '2027' (drop legacy
--       overloads to avoid 42725 ambiguity), update legislation_sync_dashboard
--       view to dynamic active-session scoping with security_invoker = true.
--   F2: Scope all session-dependent metrics in refresh_legislation_statistics()
--       to deterministic v_current_session (keeping singleton row invariant and
--       cross-session sessions_tracked); preserve least-privilege ACLs.
--   F3: Replace unconditional UNIQUE (chamber, district) on
--       legislation_legislators with partial unique index WHERE is_current = true;
--       normalize zero-padded House districts ("001".."099" -> "1".."99");
--       add typed social/web/committees/session_term columns and backfill
--       existing rows to '103rd' (M3 transitions 104th GA seats cleanly).
--   F4: Create shared public.resolve_sponsor_legislator_id(...) with arithmetic
--       GA term derivation, Missouri Senate name/district parsing, leading-zero
--       normalization, and 2027 freshman mis-link guards; wire into trigger and
--       batch RPC; run one-time idempotent re-link pass.
--   F5: Drop per-row HTTP firehose trigger trg_extract_bill_text_on_insert and
--       orphaned function; update pg_cron job extract-bill-text-batch-catchup
--       (#72) from session '2026' to '2027' preserving its Vault secret wrapper.
--
-- Idempotency: Safe to execute repeatedly with zero errors and zero duplicate
-- side effects.
-- ============================================================================

BEGIN;

-- ============================================================================
-- F1: DB Session Parameterization & Sync Dashboard View
-- ============================================================================

-- Drop legacy 1-arg / 0-arg overloads first so adding p_session DEFAULT '2027'
-- does not leave ambiguous overloads (SQLSTATE 42725).
DROP FUNCTION IF EXISTS public.get_bills_for_detail_sync(integer);
DROP FUNCTION IF EXISTS public.get_bills_for_text_extract(integer);
DROP FUNCTION IF EXISTS public.extract_sponsors_from_cached_data();

CREATE OR REPLACE FUNCTION public.get_bills_for_detail_sync(
  p_limit integer DEFAULT 10,
  p_session text DEFAULT '2027'
)
RETURNS TABLE(
  bill_id uuid,
  bill_identifier text,
  openstates_bill_id text,
  last_synced timestamp with time zone,
  priority integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  RETURN QUERY
  SELECT
    ltb.id,
    ltb.bill_identifier,
    ltb.openstates_bill_id,
    bss.last_detail_sync_at,
    CASE
      WHEN bss.last_detail_sync_at IS NULL THEN 1
      WHEN bss.detail_sync_error IS NOT NULL AND bss.detail_sync_error NOT LIKE '%429%' THEN 3
      ELSE 2
    END AS priority
  FROM public.legislation_tracked_bills ltb
  LEFT JOIN public.legislation_bill_sync_status bss ON bss.bill_id = ltb.id
  WHERE ltb.session = p_session
    AND COALESCE(ltb.is_archived, FALSE) = FALSE
    AND (bss.needs_detail_sync = TRUE OR bss.bill_id IS NULL)
    AND (bss.detail_sync_error IS NULL OR bss.detail_sync_error NOT LIKE '%No PDF%')
  ORDER BY priority ASC, bss.last_detail_sync_at ASC NULLS FIRST
  LIMIT p_limit;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_bills_for_detail_sync(integer, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_bills_for_detail_sync(integer, text) TO service_role;

CREATE OR REPLACE FUNCTION public.get_bills_for_text_extract(
  p_limit integer DEFAULT 10,
  p_session text DEFAULT '2027'
)
RETURNS TABLE(
  bill_id uuid,
  bill_identifier text,
  openstates_bill_id text,
  current_bill_text_url text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  RETURN QUERY
  SELECT
    ltb.id,
    ltb.bill_identifier,
    ltb.openstates_bill_id,
    ltb.current_bill_text_url
  FROM public.legislation_tracked_bills ltb
  LEFT JOIN public.legislation_bill_sync_status bss ON bss.bill_id = ltb.id
  WHERE ltb.session = p_session
    AND COALESCE(ltb.is_archived, FALSE) = FALSE
    AND (bss.needs_text_extract = TRUE OR bss.bill_id IS NULL)
    AND ltb.current_bill_text IS NULL
    AND (ltb.sync_error IS NULL OR ltb.sync_error NOT LIKE '%No PDF%')
    AND (bss.text_extract_error IS NULL OR bss.text_extract_error NOT LIKE '%No PDF%')
  ORDER BY bss.last_text_extract_at ASC NULLS FIRST
  LIMIT p_limit;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_bills_for_text_extract(integer, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_bills_for_text_extract(integer, text) TO service_role;

CREATE OR REPLACE FUNCTION public.extract_sponsors_from_cached_data(
  p_session text DEFAULT '2027'
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  total_inserted INT := 0;
  batch_count INT;
  r RECORD;
BEGIN
  FOR r IN
    SELECT
      ltb.id AS bill_id,
      ltb.bill_identifier,
      ltb.openstates_data->'sponsorships' AS sponsorships
    FROM public.legislation_tracked_bills ltb
    WHERE ltb.session = p_session
      AND CASE
        WHEN jsonb_typeof(ltb.openstates_data->'sponsorships') = 'array'
        THEN jsonb_array_length(ltb.openstates_data->'sponsorships') > 0
        ELSE FALSE
      END
      AND NOT EXISTS (
        SELECT 1 FROM public.legislation_bill_sponsors lbs WHERE lbs.bill_id = ltb.id
      )
    LIMIT 100
  LOOP
    INSERT INTO public.legislation_bill_sponsors (
      bill_id, openstates_sponsorship_id, name, entity_type, is_primary,
      sponsorship_classification, openstates_person_id, party, role_title,
      role_org_classification, district, division_id, chamber
    )
    SELECT
      r.bill_id,
      s->>'id',
      s->>'name',
      COALESCE(s->>'entity_type', 'person'),
      (s->>'primary')::boolean,
      s->>'classification',
      s->'person'->>'id',
      s->'person'->>'party',
      s->'person'->'current_role'->>'title',
      s->'person'->'current_role'->>'org_classification',
      NULLIF(ltrim(TRIM(COALESCE(s->'person'->'current_role'->>'district', '')), '0'), ''),
      s->'person'->'current_role'->>'division_id',
      s->'person'->'current_role'->>'org_classification'
    FROM jsonb_array_elements(r.sponsorships) AS s
    ON CONFLICT (bill_id, name, sponsorship_classification) DO NOTHING;

    GET DIAGNOSTICS batch_count = ROW_COUNT;
    total_inserted := total_inserted + batch_count;
  END LOOP;

  RETURN total_inserted;
END;
$function$;

REVOKE ALL ON FUNCTION public.extract_sponsors_from_cached_data(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.extract_sponsors_from_cached_data(text) TO service_role;

-- Recreate legislation_sync_dashboard with dynamic active-session scoping and
-- preserve security_invoker = true + least-privilege grants from 20261204_02.
DROP VIEW IF EXISTS public.legislation_sync_dashboard;

CREATE VIEW public.legislation_sync_dashboard
WITH (security_invoker = true) AS
WITH active_session AS (
  SELECT COALESCE(
    (
      SELECT ltb.session
      FROM public.legislation_tracked_bills ltb
      WHERE ltb.session IS NOT NULL
      GROUP BY ltb.session
      ORDER BY
        substring(ltb.session FROM '^\d{4}') DESC NULLS LAST,
        (ltb.session ~ '^\d{4}$') DESC,
        ltb.session DESC
      LIMIT 1
    ),
    '2027'::text
  ) AS session
)
SELECT
  active_session.session AS current_session,
  (SELECT count(*)
     FROM public.legislation_api_keys k
    WHERE k.is_active AND NOT k.is_rate_limited AND k.calls_today < k.calls_limit) AS keys_available,
  (SELECT count(*)
     FROM public.legislation_api_keys k
    WHERE k.is_rate_limited) AS keys_rate_limited,
  (SELECT COALESCE(sum(k.calls_limit - k.calls_today), 0::bigint)
     FROM public.legislation_api_keys k
    WHERE k.is_active AND NOT k.is_rate_limited) AS total_calls_remaining,
  (SELECT COALESCE(sum(k.calls_today), 0::bigint)
     FROM public.legislation_api_keys k) AS total_calls_used_today,
  (SELECT count(*)
     FROM public.legislation_tracked_bills ltb
    WHERE ltb.session = active_session.session) AS total_bills_current_session,
  (SELECT count(*)
     FROM public.legislation_bill_sync_status bss
     JOIN public.legislation_tracked_bills ltb ON ltb.id = bss.bill_id
    WHERE ltb.session = active_session.session AND bss.needs_detail_sync = true) AS bills_need_detail_sync,
  (SELECT count(*)
     FROM public.legislation_bill_sync_status bss
     JOIN public.legislation_tracked_bills ltb ON ltb.id = bss.bill_id
    WHERE ltb.session = active_session.session AND bss.needs_text_extract = true) AS bills_need_text_extract,
  (SELECT count(*)
     FROM public.legislation_bill_sync_status bss
     JOIN public.legislation_tracked_bills ltb ON ltb.id = bss.bill_id
    WHERE ltb.session = active_session.session AND bss.needs_sponsor_link = true) AS bills_need_sponsor_link,
  (SELECT count(*)
     FROM public.legislation_bill_sync_status bss
     JOIN public.legislation_tracked_bills ltb ON ltb.id = bss.bill_id
    WHERE ltb.session = active_session.session AND bss.last_detail_sync_at IS NOT NULL) AS bills_detail_synced,
  (SELECT count(*)
     FROM public.legislation_tracked_bills ltb
    WHERE ltb.session = active_session.session AND ltb.current_bill_text IS NOT NULL) AS bills_with_text,
  (SELECT count(DISTINCT lbs.bill_id)
     FROM public.legislation_bill_sponsors lbs
     JOIN public.legislation_tracked_bills ltb ON ltb.id = lbs.bill_id
    WHERE ltb.session = active_session.session) AS bills_with_sponsors,
  (SELECT count(*)
     FROM public.legislation_bill_sync_status bss
     JOIN public.legislation_tracked_bills ltb ON ltb.id = bss.bill_id
    WHERE ltb.session = active_session.session AND bss.detail_sync_error IS NOT NULL) AS detail_sync_errors,
  (SELECT count(*)
     FROM public.legislation_bill_sync_status bss
     JOIN public.legislation_tracked_bills ltb ON ltb.id = bss.bill_id
    WHERE ltb.session = active_session.session AND bss.text_extract_error IS NOT NULL) AS text_extract_errors,
  (SELECT count(*)
     FROM public.legislation_tracked_bills ltb
    WHERE ltb.session = active_session.session AND ltb.sync_error LIKE '%429%') AS rate_limit_errors
FROM active_session;

REVOKE ALL ON public.legislation_sync_dashboard FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.legislation_sync_dashboard TO authenticated, service_role;

-- ============================================================================
-- F2: Session-Scoped Statistics (Singleton public.legislation_statistics)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.refresh_legislation_statistics()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_start_time timestamptz;
  v_stats_id uuid;
  v_current_session text;
  v_dem_legislators bigint;
  v_rep_legislators bigint;
BEGIN
  v_start_time := clock_timestamp();

  -- Maintain 1-row singleton invariant required by CRM .single() queries
  SELECT id INTO v_stats_id FROM public.legislation_statistics LIMIT 1;

  IF v_stats_id IS NULL THEN
    INSERT INTO public.legislation_statistics (id) VALUES (gen_random_uuid())
    RETURNING id INTO v_stats_id;
  END IF;

  -- Deterministically pick newest regular session (highest 4-digit year,
  -- preferring 4-digit regular session over special-session suffixes; fallback '2027')
  SELECT COALESCE(
    (
      SELECT ltb.session
      FROM public.legislation_tracked_bills ltb
      WHERE ltb.session IS NOT NULL
      GROUP BY ltb.session
      ORDER BY
        substring(ltb.session FROM '^\d{4}') DESC NULLS LAST,
        (ltb.session ~ '^\d{4}$') DESC,
        ltb.session DESC
      LIMIT 1
    ),
    '2027'::text
  ) INTO v_current_session;

  SELECT
    COUNT(*) FILTER (WHERE party = 'Democratic'),
    COUNT(*) FILTER (WHERE party = 'Republican')
  INTO v_dem_legislators, v_rep_legislators
  FROM public.legislation_legislators
  WHERE is_current = true;

  UPDATE public.legislation_statistics
  SET
    updated_at = now(),
    last_computed_at = now(),
    current_session = v_current_session,

    -- ==================== BILL COUNTS (CURRENT SESSION) ====================
    total_bills = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
    ),
    total_active_bills = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND is_archived = false
    ),
    total_archived_bills = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND is_archived = true
    ),

    -- Bills by chamber (explicit parentheses around OR predicates)
    house_bills_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
        AND (bill_identifier LIKE 'HB%' OR bill_identifier LIKE 'HCR%' OR bill_identifier LIKE 'HJR%')
    ),
    senate_bills_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
        AND (bill_identifier LIKE 'SB%' OR bill_identifier LIKE 'SCR%' OR bill_identifier LIKE 'SJR%')
    ),

    bills_current_session_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
    ),

    -- All tracked sessions (unscoped across historical + active sessions)
    sessions_tracked = (
      SELECT COALESCE(jsonb_agg(DISTINCT session ORDER BY session DESC), '[]'::jsonb)
      FROM public.legislation_tracked_bills
      WHERE session IS NOT NULL
    ),

    -- ==================== POSITION COUNTS ====================
    support_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND position = 'support'
    ),
    oppose_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND position = 'oppose'
    ),
    watching_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND position = 'watching'
    ),
    neutral_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND position = 'neutral'
    ),
    no_position_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND position IS NULL
    ),

    -- ==================== PRIORITY COUNTS ====================
    critical_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND priority = 'critical'
    ),
    high_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND priority = 'high'
    ),
    medium_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND priority = 'medium'
    ),
    low_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND priority = 'low'
    ),
    no_priority_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND priority IS NULL
    ),

    -- ==================== PASSAGE STATUS ====================
    passed_lower_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND passed_lower = true
    ),
    passed_upper_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND passed_upper = true
    ),
    passed_both_chambers_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND passed_lower = true AND passed_upper = true
    ),
    signed_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND signed_by_governor = true
    ),
    vetoed_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND vetoed = true
    ),

    -- ==================== SPONSOR COUNTS BY PARTY ====================
    democrat_primary_sponsor_count = (
      SELECT COUNT(DISTINCT bs.bill_id)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session
        AND bs.is_primary = true AND bs.party = 'Democratic'
    ),
    republican_primary_sponsor_count = (
      SELECT COUNT(DISTINCT bs.bill_id)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session
        AND bs.is_primary = true AND bs.party = 'Republican'
    ),
    democrat_cosponsor_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session
        AND bs.is_primary = false AND bs.party = 'Democratic'
    ),
    republican_cosponsor_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session
        AND bs.is_primary = false AND bs.party = 'Republican'
    ),
    total_democrat_sponsorships = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session
        AND bs.party = 'Democratic'
    ),
    total_republican_sponsorships = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session
        AND bs.party = 'Republican'
    ),

    -- ==================== BIPARTISAN ANALYSIS ====================
    -- GROUP BY + HAVING bool_or(...) avoids NOT IN NULL hazards.
    bipartisan_bills_count = (
      SELECT COUNT(*)
      FROM (
        SELECT bs.bill_id
        FROM public.legislation_bill_sponsors bs
        JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
        WHERE tb.session = v_current_session
        GROUP BY bs.bill_id
        HAVING COALESCE(bool_or(bs.party = 'Democratic'), false)
           AND COALESCE(bool_or(bs.party = 'Republican'), false)
      ) sub
    ),
    democrat_only_bills_count = (
      SELECT COUNT(*)
      FROM (
        SELECT bs.bill_id
        FROM public.legislation_bill_sponsors bs
        JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
        WHERE tb.session = v_current_session
        GROUP BY bs.bill_id
        HAVING COALESCE(bool_or(bs.party = 'Democratic'), false)
           AND NOT COALESCE(bool_or(bs.party = 'Republican'), false)
      ) sub
    ),
    republican_only_bills_count = (
      SELECT COUNT(*)
      FROM (
        SELECT bs.bill_id
        FROM public.legislation_bill_sponsors bs
        JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
        WHERE tb.session = v_current_session
        GROUP BY bs.bill_id
        HAVING COALESCE(bool_or(bs.party = 'Republican'), false)
           AND NOT COALESCE(bool_or(bs.party = 'Democratic'), false)
      ) sub
    ),

    -- ==================== BILL TEXT STATUS ====================
    bills_with_text_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND current_bill_text IS NOT NULL
    ),
    bills_without_text_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND current_bill_text IS NULL
    ),
    bills_with_pdf_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND current_bill_pdf_path IS NOT NULL
    ),
    bills_text_deferred_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND text_extraction_deferred = true
    ),
    total_bill_text_word_count = (
      SELECT COALESCE(SUM(current_bill_text_word_count), 0)
      FROM public.legislation_tracked_bills
      WHERE session = v_current_session
    ),
    avg_bill_text_word_count = (
      SELECT COALESCE(AVG(current_bill_text_word_count), 0)
      FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND current_bill_text_word_count > 0
    ),

    -- ==================== AI ANALYSIS STATUS ====================
    bills_ai_analyzed_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_analyzed_at IS NOT NULL AND ai_analysis_error IS NULL
    ),
    bills_ai_pending_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_analysis_pending = true
    ),
    bills_ai_error_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_analysis_error IS NOT NULL
    ),
    bills_awaiting_ai_analysis_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
        AND current_bill_text IS NOT NULL
        AND ai_analyzed_at IS NULL
        AND ai_analysis_pending = false
        AND ai_analysis_error IS NULL
    ),

    -- AI Recommendations
    ai_recommends_support_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_position_recommendation = 'support'
    ),
    ai_recommends_oppose_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_position_recommendation = 'oppose'
    ),
    ai_recommends_watching_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_position_recommendation = 'watching'
    ),
    ai_recommends_neutral_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_position_recommendation = 'neutral'
    ),
    ai_recommends_critical_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_priority_recommendation = 'critical'
    ),
    ai_recommends_high_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_priority_recommendation = 'high'
    ),
    ai_recommends_medium_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_priority_recommendation = 'medium'
    ),
    ai_recommends_low_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session AND ai_priority_recommendation = 'low'
    ),

    -- ==================== ACTIONS ====================
    total_actions_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_actions ba
      JOIN public.legislation_tracked_bills tb ON tb.id = ba.bill_id
      WHERE tb.session = v_current_session
    ),
    bills_with_recent_action_7d_count = (
      SELECT COUNT(DISTINCT ba.bill_id)
      FROM public.legislation_bill_actions ba
      JOIN public.legislation_tracked_bills tb ON tb.id = ba.bill_id
      WHERE tb.session = v_current_session
        AND ba.action_date >= CURRENT_DATE - INTERVAL '7 days'
    ),
    bills_with_recent_action_30d_count = (
      SELECT COUNT(DISTINCT ba.bill_id)
      FROM public.legislation_bill_actions ba
      JOIN public.legislation_tracked_bills tb ON tb.id = ba.bill_id
      WHERE tb.session = v_current_session
        AND ba.action_date >= CURRENT_DATE - INTERVAL '30 days'
    ),
    avg_actions_per_bill = (
      SELECT COALESCE(AVG(action_count), 0)
      FROM public.legislation_tracked_bills
      WHERE session = v_current_session
    ),
    actions_this_week = (
      SELECT COUNT(*)
      FROM public.legislation_bill_actions ba
      JOIN public.legislation_tracked_bills tb ON tb.id = ba.bill_id
      WHERE tb.session = v_current_session
        AND ba.action_date >= date_trunc('week', CURRENT_DATE)
    ),
    actions_this_month = (
      SELECT COUNT(*)
      FROM public.legislation_bill_actions ba
      JOIN public.legislation_tracked_bills tb ON tb.id = ba.bill_id
      WHERE tb.session = v_current_session
        AND ba.action_date >= date_trunc('month', CURRENT_DATE)
    ),

    -- ==================== VOTES ====================
    total_votes_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_votes bv
      JOIN public.legislation_tracked_bills tb ON tb.id = bv.bill_id
      WHERE tb.session = v_current_session
    ),
    votes_passed_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_votes bv
      JOIN public.legislation_tracked_bills tb ON tb.id = bv.bill_id
      WHERE tb.session = v_current_session AND bv.result = 'pass'
    ),
    votes_failed_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_votes bv
      JOIN public.legislation_tracked_bills tb ON tb.id = bv.bill_id
      WHERE tb.session = v_current_session AND bv.result = 'fail'
    ),
    avg_votes_per_bill = (
      SELECT COALESCE(AVG(vote_count), 0)
      FROM public.legislation_tracked_bills
      WHERE session = v_current_session
    ),
    votes_this_week = (
      SELECT COUNT(*)
      FROM public.legislation_bill_votes bv
      JOIN public.legislation_tracked_bills tb ON tb.id = bv.bill_id
      WHERE tb.session = v_current_session
        AND bv.vote_date >= date_trunc('week', CURRENT_DATE)
    ),
    votes_this_month = (
      SELECT COUNT(*)
      FROM public.legislation_bill_votes bv
      JOIN public.legislation_tracked_bills tb ON tb.id = bv.bill_id
      WHERE tb.session = v_current_session
        AND bv.vote_date >= date_trunc('month', CURRENT_DATE)
    ),

    -- ==================== DOCUMENTS & VERSIONS ====================
    total_documents_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_documents bd
      JOIN public.legislation_tracked_bills tb ON tb.id = bd.bill_id
      WHERE tb.session = v_current_session AND bd.document_type = 'document'
    ),
    total_versions_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_documents bd
      JOIN public.legislation_tracked_bills tb ON tb.id = bd.bill_id
      WHERE tb.session = v_current_session AND bd.document_type = 'version'
    ),

    -- ==================== SPONSORS ====================
    total_sponsors_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session
    ),
    total_primary_sponsors_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session AND bs.is_primary = true
    ),
    total_cosponsors_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session AND bs.is_primary = false
    ),
    avg_sponsors_per_bill = (
      SELECT COALESCE(AVG(sponsor_count), 0)
      FROM public.legislation_tracked_bills
      WHERE session = v_current_session
    ),
    unique_sponsors_count = (
      SELECT COUNT(DISTINCT bs.name)
      FROM public.legislation_bill_sponsors bs
      JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
      WHERE tb.session = v_current_session AND bs.entity_type = 'person'
    ),

    -- ==================== LEGISLATORS (CURRENT ROSTER) ====================
    total_legislators_count = (
      SELECT COUNT(*) FROM public.legislation_legislators WHERE is_current = true
    ),
    house_legislators_count = (
      SELECT COUNT(*) FROM public.legislation_legislators WHERE is_current = true AND chamber = 'lower'
    ),
    senate_legislators_count = (
      SELECT COUNT(*) FROM public.legislation_legislators WHERE is_current = true AND chamber = 'upper'
    ),
    democrat_legislators_count = v_dem_legislators,
    republican_legislators_count = v_rep_legislators,

    -- ==================== CATEGORIES & TAGS ====================
    bills_with_categories_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
        AND categories IS NOT NULL AND array_length(categories, 1) > 0
    ),
    bills_with_tags_count = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
        AND tags IS NOT NULL AND array_length(tags, 1) > 0
    ),
    top_categories = (
      SELECT COALESCE(jsonb_agg(cat_data ORDER BY cnt DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object('category', category, 'count', COUNT(*)) AS cat_data, COUNT(*) AS cnt
        FROM public.legislation_tracked_bills tb, unnest(tb.categories) AS category
        WHERE tb.session = v_current_session
        GROUP BY category
        ORDER BY COUNT(*) DESC
        LIMIT 20
      ) sub
    ),
    top_subjects = (
      SELECT COALESCE(jsonb_agg(subj_data ORDER BY cnt DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object('subject', subject, 'count', COUNT(*)) AS subj_data, COUNT(*) AS cnt
        FROM public.legislation_tracked_bills tb, unnest(tb.subjects) AS subject
        WHERE tb.session = v_current_session
        GROUP BY subject
        ORDER BY COUNT(*) DESC
        LIMIT 20
      ) sub
    ),

    -- ==================== ALERTS (GLOBAL + CURRENT SESSION) ====================
    total_alerts_count = (
      SELECT COUNT(*)
      FROM public.legislation_alerts a
      LEFT JOIN public.legislation_tracked_bills tb ON tb.id = a.bill_id
      WHERE a.bill_id IS NULL OR tb.session = v_current_session
    ),
    active_alerts_count = (
      SELECT COUNT(*)
      FROM public.legislation_alerts a
      LEFT JOIN public.legislation_tracked_bills tb ON tb.id = a.bill_id
      WHERE a.is_active = true
        AND (a.bill_id IS NULL OR tb.session = v_current_session)
    ),
    alerts_sent_today_count = (
      SELECT COUNT(*)
      FROM public.legislation_alert_history ah
      LEFT JOIN public.legislation_tracked_bills tb ON tb.id = ah.bill_id
      WHERE ah.created_at >= CURRENT_DATE
        AND (ah.bill_id IS NULL OR tb.session = v_current_session)
    ),
    alerts_sent_this_week_count = (
      SELECT COUNT(*)
      FROM public.legislation_alert_history ah
      LEFT JOIN public.legislation_tracked_bills tb ON tb.id = ah.bill_id
      WHERE ah.created_at >= date_trunc('week', CURRENT_DATE)
        AND (ah.bill_id IS NULL OR tb.session = v_current_session)
    ),

    -- ==================== NOTES ====================
    total_notes_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_notes bn
      JOIN public.legislation_tracked_bills tb ON tb.id = bn.bill_id
      WHERE tb.session = v_current_session
    ),
    bills_with_notes_count = (
      SELECT COUNT(DISTINCT bn.bill_id)
      FROM public.legislation_bill_notes bn
      JOIN public.legislation_tracked_bills tb ON tb.id = bn.bill_id
      WHERE tb.session = v_current_session
    ),

    -- ==================== SYNC STATUS ====================
    last_full_sync_at = (
      SELECT MAX(completed_at) FROM public.legislation_sync_log
      WHERE sync_type = 'full' AND status = 'success'
    ),
    last_incremental_sync_at = (
      SELECT MAX(completed_at) FROM public.legislation_sync_log
      WHERE sync_type = 'incremental' AND status = 'success'
    ),
    bills_needing_detail_sync_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sync_status bss
      JOIN public.legislation_tracked_bills tb ON tb.id = bss.bill_id
      WHERE tb.session = v_current_session AND bss.needs_detail_sync = true
    ),
    bills_needing_text_extract_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sync_status bss
      JOIN public.legislation_tracked_bills tb ON tb.id = bss.bill_id
      WHERE tb.session = v_current_session AND bss.needs_text_extract = true
    ),
    bills_needing_sponsor_link_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sync_status bss
      JOIN public.legislation_tracked_bills tb ON tb.id = bss.bill_id
      WHERE tb.session = v_current_session AND bss.needs_sponsor_link = true
    ),
    bills_with_sync_errors_count = (
      SELECT COUNT(*)
      FROM public.legislation_bill_sync_status bss
      JOIN public.legislation_tracked_bills tb ON tb.id = bss.bill_id
      WHERE tb.session = v_current_session
        AND (
          bss.detail_sync_error IS NOT NULL
          OR bss.text_extract_error IS NOT NULL
          OR bss.sponsor_link_error IS NOT NULL
        )
    ),

    -- ==================== TIME-BASED METRICS ====================
    bills_introduced_this_week = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
        AND first_action_date >= date_trunc('week', CURRENT_DATE)
    ),
    bills_introduced_this_month = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
        AND first_action_date >= date_trunc('month', CURRENT_DATE)
    ),
    bills_introduced_this_year = (
      SELECT COUNT(*) FROM public.legislation_tracked_bills
      WHERE session = v_current_session
        AND first_action_date >= date_trunc('year', CURRENT_DATE)
    ),

    -- Bill type counts
    bill_type_counts = (
      SELECT COALESCE(jsonb_object_agg(bill_type, cnt), '{}'::jsonb)
      FROM (
        SELECT
          CASE
            WHEN bill_identifier LIKE 'HB%' THEN 'HB'
            WHEN bill_identifier LIKE 'SB%' THEN 'SB'
            WHEN bill_identifier LIKE 'HCR%' THEN 'HCR'
            WHEN bill_identifier LIKE 'SCR%' THEN 'SCR'
            WHEN bill_identifier LIKE 'HJR%' THEN 'HJR'
            WHEN bill_identifier LIKE 'SJR%' THEN 'SJR'
            ELSE 'Other'
          END AS bill_type,
          COUNT(*) AS cnt
        FROM public.legislation_tracked_bills
        WHERE session = v_current_session
        GROUP BY 1
      ) sub
    ),

    -- ==================== TOP 30 SPONSOR LEADERBOARDS ====================
    top_30_democrat_primary_sponsors = (
      SELECT COALESCE(jsonb_agg(sponsor_data ORDER BY cnt DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object(
          'name', bs.name,
          'legislator_id', bs.legislator_id,
          'district', bs.district,
          'chamber', bs.chamber,
          'count', COUNT(*)
        ) AS sponsor_data, COUNT(*) AS cnt
        FROM public.legislation_bill_sponsors bs
        JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
        WHERE tb.session = v_current_session
          AND bs.is_primary = true AND bs.party = 'Democratic' AND bs.entity_type = 'person'
        GROUP BY bs.name, bs.legislator_id, bs.district, bs.chamber
        ORDER BY COUNT(*) DESC
        LIMIT 30
      ) sub
    ),
    top_30_republican_primary_sponsors = (
      SELECT COALESCE(jsonb_agg(sponsor_data ORDER BY cnt DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object(
          'name', bs.name,
          'legislator_id', bs.legislator_id,
          'district', bs.district,
          'chamber', bs.chamber,
          'count', COUNT(*)
        ) AS sponsor_data, COUNT(*) AS cnt
        FROM public.legislation_bill_sponsors bs
        JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
        WHERE tb.session = v_current_session
          AND bs.is_primary = true AND bs.party = 'Republican' AND bs.entity_type = 'person'
        GROUP BY bs.name, bs.legislator_id, bs.district, bs.chamber
        ORDER BY COUNT(*) DESC
        LIMIT 30
      ) sub
    ),
    top_30_democrat_cosponsors = (
      SELECT COALESCE(jsonb_agg(sponsor_data ORDER BY cnt DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object(
          'name', bs.name,
          'legislator_id', bs.legislator_id,
          'district', bs.district,
          'chamber', bs.chamber,
          'count', COUNT(*)
        ) AS sponsor_data, COUNT(*) AS cnt
        FROM public.legislation_bill_sponsors bs
        JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
        WHERE tb.session = v_current_session
          AND bs.is_primary = false AND bs.party = 'Democratic' AND bs.entity_type = 'person'
        GROUP BY bs.name, bs.legislator_id, bs.district, bs.chamber
        ORDER BY COUNT(*) DESC
        LIMIT 30
      ) sub
    ),
    top_30_republican_cosponsors = (
      SELECT COALESCE(jsonb_agg(sponsor_data ORDER BY cnt DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object(
          'name', bs.name,
          'legislator_id', bs.legislator_id,
          'district', bs.district,
          'chamber', bs.chamber,
          'count', COUNT(*)
        ) AS sponsor_data, COUNT(*) AS cnt
        FROM public.legislation_bill_sponsors bs
        JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
        WHERE tb.session = v_current_session
          AND bs.is_primary = false AND bs.party = 'Republican' AND bs.entity_type = 'person'
        GROUP BY bs.name, bs.legislator_id, bs.district, bs.chamber
        ORDER BY COUNT(*) DESC
        LIMIT 30
      ) sub
    ),

    -- Top 10 most sponsored / active bills in current session
    top_10_most_sponsored_bills = (
      SELECT COALESCE(jsonb_agg(bill_data ORDER BY cnt DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object(
          'bill_id', tb.id,
          'bill_identifier', tb.bill_identifier,
          'title', tb.title,
          'sponsor_count', tb.sponsor_count
        ) AS bill_data, tb.sponsor_count AS cnt
        FROM public.legislation_tracked_bills tb
        WHERE tb.session = v_current_session AND tb.sponsor_count > 0
        ORDER BY tb.sponsor_count DESC
        LIMIT 10
      ) sub
    ),
    top_10_most_active_bills = (
      SELECT COALESCE(jsonb_agg(bill_data ORDER BY cnt DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object(
          'bill_id', tb.id,
          'bill_identifier', tb.bill_identifier,
          'title', tb.title,
          'action_count', tb.action_count,
          'latest_action_date', tb.latest_action_date
        ) AS bill_data, tb.action_count AS cnt
        FROM public.legislation_tracked_bills tb
        WHERE tb.session = v_current_session AND tb.action_count > 0
        ORDER BY tb.action_count DESC
        LIMIT 10
      ) sub
    ),

    -- ==================== AVERAGES PER LEGISLATOR ====================
    avg_bills_per_democrat_legislator = (
      SELECT CASE
        WHEN v_dem_legislators > 0
        THEN (
          SELECT COUNT(*)
          FROM public.legislation_bill_sponsors bs
          JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
          WHERE tb.session = v_current_session AND bs.party = 'Democratic'
        )::numeric / v_dem_legislators
        ELSE 0
      END
    ),
    avg_bills_per_republican_legislator = (
      SELECT CASE
        WHEN v_rep_legislators > 0
        THEN (
          SELECT COUNT(*)
          FROM public.legislation_bill_sponsors bs
          JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
          WHERE tb.session = v_current_session AND bs.party = 'Republican'
        )::numeric / v_rep_legislators
        ELSE 0
      END
    ),
    avg_primary_bills_per_democrat_legislator = (
      SELECT CASE
        WHEN v_dem_legislators > 0
        THEN (
          SELECT COUNT(*)
          FROM public.legislation_bill_sponsors bs
          JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
          WHERE tb.session = v_current_session AND bs.party = 'Democratic' AND bs.is_primary = true
        )::numeric / v_dem_legislators
        ELSE 0
      END
    ),
    avg_primary_bills_per_republican_legislator = (
      SELECT CASE
        WHEN v_rep_legislators > 0
        THEN (
          SELECT COUNT(*)
          FROM public.legislation_bill_sponsors bs
          JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
          WHERE tb.session = v_current_session AND bs.party = 'Republican' AND bs.is_primary = true
        )::numeric / v_rep_legislators
        ELSE 0
      END
    ),
    avg_cosponsored_bills_per_democrat_legislator = (
      SELECT CASE
        WHEN v_dem_legislators > 0
        THEN (
          SELECT COUNT(*)
          FROM public.legislation_bill_sponsors bs
          JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
          WHERE tb.session = v_current_session AND bs.party = 'Democratic' AND bs.is_primary = false
        )::numeric / v_dem_legislators
        ELSE 0
      END
    ),
    avg_cosponsored_bills_per_republican_legislator = (
      SELECT CASE
        WHEN v_rep_legislators > 0
        THEN (
          SELECT COUNT(*)
          FROM public.legislation_bill_sponsors bs
          JOIN public.legislation_tracked_bills tb ON tb.id = bs.bill_id
          WHERE tb.session = v_current_session AND bs.party = 'Republican' AND bs.is_primary = false
        )::numeric / v_rep_legislators
        ELSE 0
      END
    ),

    -- Computation duration
    computation_duration_ms = ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_start_time)) * 1000)::integer

  WHERE id = v_stats_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.refresh_legislation_statistics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_legislation_statistics() TO service_role;

ALTER FUNCTION public.get_legislation_statistics(text) SET search_path = public, pg_temp;
REVOKE ALL ON FUNCTION public.get_legislation_statistics(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_legislation_statistics(text) TO authenticated, service_role;

-- ============================================================================
-- F3: Legislator Roster Schema & District Normalization
-- ============================================================================

-- 1. Drop unconditional UNIQUE (chamber, district) so historical is_current = false
--    103rd GA legislators can remain intact for 2026 sponsor FKs while incoming
--    104th GA legislators occupy (chamber, district) with is_current = true.
ALTER TABLE public.legislation_legislators
  DROP CONSTRAINT IF EXISTS legislation_legislators_chamber_district_unique;

-- 2. Normalize zero-padded House districts ("001".."099" -> "1".."99").
UPDATE public.legislation_legislators
SET district = ltrim(district, '0'),
    updated_at = NOW()
WHERE district ~ '^0+[0-9]+$';

-- 3. Enforce uniqueness on active seats only.
CREATE UNIQUE INDEX IF NOT EXISTS idx_legislation_legislators_current_chamber_district
  ON public.legislation_legislators (chamber, district)
  WHERE is_current = true;

-- 3b. Enforce canonical unpadded district format at the DB layer so no writer
--     can insert '002' alongside '2' and bypass the partial unique index.
DO $check$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.legislation_legislators'::regclass
      AND conname = 'legislation_legislators_district_unpadded_check'
  ) THEN
    ALTER TABLE public.legislation_legislators
      ADD CONSTRAINT legislation_legislators_district_unpadded_check
      CHECK (district !~ '^0+[0-9]+$');
  END IF;
END
$check$;

-- 4. Add typed social/web/committees/session_term profile columns idempotently.
ALTER TABLE public.legislation_legislators
  ADD COLUMN IF NOT EXISTS linkedin text,
  ADD COLUMN IF NOT EXISTS bluesky text,
  ADD COLUMN IF NOT EXISTS tiktok text,
  ADD COLUMN IF NOT EXISTS youtube text,
  ADD COLUMN IF NOT EXISTS ballotpedia_url text,
  ADD COLUMN IF NOT EXISTS committees jsonb NOT NULL DEFAULT '[]'::jsonb,
  ADD COLUMN IF NOT EXISTS session_term text;

-- 5. Tag existing untagged 103rd GA rows as '103rd'.
--    NOTE FOR M3 (104th GA Roster Transition): When M3 transitions the roster
--    for the 104th General Assembly (2027-2028), returning incumbents should
--    have session_term updated to '104th' (remaining is_current = true),
--    departing 103rd GA members should be marked is_current = false (retaining
--    session_term = '103rd'), and newly inserted freshmen should be created
--    with session_term = '104th' and is_current = true.
UPDATE public.legislation_legislators
SET session_term = '103rd',
    updated_at = NOW()
WHERE session_term IS NULL;

-- ============================================================================
-- F4: Sponsor Auto-Linking Resolver, Trigger & Batch RPC
-- ============================================================================

-- Shared resolver used by both trg_link_sponsor_to_legislator (row trigger)
-- and link_sponsors_to_legislators() (batch RPC).
CREATE OR REPLACE FUNCTION public.resolve_sponsor_legislator_id(
  p_bill_id uuid,
  p_openstates_person_id text,
  p_name text,
  p_chamber text,
  p_district text
)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_legislator_id uuid;
  v_bill_session text;
  v_bill_chamber text;
  v_effective_chamber text;
  v_session_year integer;
  v_ga_num integer;
  v_expected_term text;
  v_norm_district text;
  v_parsed_first text;
  v_parsed_last text;
  v_parsed_district text;
  v_reconstructed_name text;
  v_effective_district text;
  v_trimmed_name text;
  v_clean_name text;
  v_lower_clean text;
  v_lower_parsed_last text;
  v_lower_parsed_first text;
  v_trimmed_os_id text;
  v_match text[];
BEGIN
  v_trimmed_os_id := NULLIF(TRIM(COALESCE(p_openstates_person_id, '')), '');
  v_trimmed_name := NULLIF(regexp_replace(TRIM(COALESCE(p_name, '')), '\s+', ' ', 'g'), '');

  -- Nothing to match on: never blindly resolve a nameless row without person ID
  IF v_trimmed_os_id IS NULL AND v_trimmed_name IS NULL THEN
    RETURN NULL;
  END IF;

  -- Never link legislative committees or non-person organizations
  IF v_trimmed_name IS NOT NULL
     AND v_trimmed_os_id IS NULL
     AND v_trimmed_name ~* '\m(committee|subcommittee|task force|commission|caucus)\M' THEN
    RETURN NULL;
  END IF;

  -- Priority 1: Exact OpenStates person ID (globally unique per person across sessions)
  IF v_trimmed_os_id IS NOT NULL THEN
    SELECT l.id INTO v_legislator_id
    FROM public.legislation_legislators l
    WHERE l.openstates_person_id = v_trimmed_os_id
    LIMIT 1;
    IF v_legislator_id IS NOT NULL THEN
      RETURN v_legislator_id;
    END IF;
  END IF;

  -- Priority 2/3 require a non-blank sponsor name (never assign by district alone)
  IF v_trimmed_name IS NULL THEN
    RETURN NULL;
  END IF;

  -- Resolve bill session & chamber context
  IF p_bill_id IS NOT NULL THEN
    SELECT b.session, b.from_organization_classification
    INTO v_bill_session, v_bill_chamber
    FROM public.legislation_tracked_bills b
    WHERE b.id = p_bill_id;
  END IF;

  v_effective_chamber := COALESCE(NULLIF(TRIM(COALESCE(p_chamber, '')), ''), v_bill_chamber);

  -- Derive Missouri General Assembly ordinal term arithmetically from session year
  -- (1st GA convened 1821; each two-year biennium maps to ((year - 1821) / 2) + 1).
  v_session_year := NULLIF(substring(COALESCE(v_bill_session, '') FROM '^\d{4}'), '')::integer;
  IF v_session_year IS NOT NULL AND v_session_year >= 1821 THEN
    v_ga_num := ((v_session_year - 1821) / 2) + 1;
    v_expected_term := v_ga_num::text || CASE
      WHEN (v_ga_num % 100) BETWEEN 11 AND 13 THEN 'th'
      WHEN (v_ga_num % 10) = 1 THEN 'st'
      WHEN (v_ga_num % 10) = 2 THEN 'nd'
      WHEN (v_ga_num % 10) = 3 THEN 'rd'
      ELSE 'th'
    END;
  END IF;

  -- Normalize explicit sponsor district (strip leading zeros)
  v_norm_district := NULLIF(ltrim(TRIM(COALESCE(p_district, '')), '0'), '');

  -- Parse Missouri Senate sponsor name formats:
  --   Format 1: "Last (Dist), First"   e.g. "Brown (26), Ben", "Gregory (15), David"
  --   Format 2: "Last, First"          e.g. "Coleman, Mary Elizabeth" (ignoring Jr./Sr./II..V)
  --   Format 3: "Last (Dist)"          e.g. "Brown (26)"
  v_match := regexp_match(v_trimmed_name, '^\s*([^,(]+?)\s*\((\d+)\)\s*,\s*(.+?)\s*$');
  IF v_match IS NOT NULL THEN
    v_parsed_last := NULLIF(TRIM(v_match[1]), '');
    v_parsed_district := NULLIF(ltrim(v_match[2], '0'), '');
    v_parsed_first := NULLIF(
      TRIM(regexp_replace(TRIM(v_match[3]), '(?:,\s*|\s+)(?:jr\.?|sr\.?|ii|iii|iv|v)$', '', 'i')),
      ''
    );
    IF v_parsed_first IS NOT NULL AND v_parsed_last IS NOT NULL THEN
      v_reconstructed_name := v_parsed_first || ' ' || v_parsed_last;
    END IF;
  ELSE
    v_match := regexp_match(v_trimmed_name, '^\s*([^,]+?)\s*,\s*(.+?)\s*$');
    IF v_match IS NOT NULL AND TRIM(v_match[2]) !~* '^(jr\.?|sr\.?|ii|iii|iv|v)$' THEN
      v_parsed_last := NULLIF(TRIM(v_match[1]), '');
      v_parsed_first := NULLIF(
        TRIM(regexp_replace(TRIM(v_match[2]), '(?:,\s*|\s+)(?:jr\.?|sr\.?|ii|iii|iv|v)$', '', 'i')),
        ''
      );
      IF v_parsed_first IS NOT NULL AND v_parsed_last IS NOT NULL THEN
        v_reconstructed_name := v_parsed_first || ' ' || v_parsed_last;
      END IF;
    ELSE
      v_match := regexp_match(v_trimmed_name, '^\s*([^,(]+?)\s*\((\d+)\)\s*$');
      IF v_match IS NOT NULL THEN
        v_parsed_last := NULLIF(TRIM(v_match[1]), '');
        v_parsed_district := NULLIF(ltrim(v_match[2], '0'), '');
      END IF;
    END IF;
  END IF;

  -- For unparsed names ("First Last", "First Last, Jr.", bare "Last"), strip
  -- any trailing generational suffix so trailing surname matching stays exact.
  v_clean_name := NULLIF(
    TRIM(regexp_replace(v_trimmed_name, '(?:,\s*|\s+)(?:jr\.?|sr\.?|ii|iii|iv|v)$', '', 'i')),
    ''
  );
  v_lower_clean := LOWER(v_clean_name);
  v_lower_parsed_last := LOWER(v_parsed_last);
  v_lower_parsed_first := LOWER(v_parsed_first);

  v_effective_district := COALESCE(v_norm_district, v_parsed_district);

  -- Priority 2: Chamber + normalized district.
  -- Guarded by non-conflicting openstates_person_id, exact/trailing-token
  -- surname agreement (no unanchored substrings), and first-name compatibility
  -- whenever a given name is supplied, so incoming freshmen or mismatched names
  -- never mis-link to an incumbent of the same seat.
  IF v_effective_chamber IS NOT NULL AND v_effective_district IS NOT NULL THEN
    SELECT c.id INTO v_legislator_id
    FROM (
      SELECT
        l.id,
        l.session_term,
        l.is_current,
        l.updated_at,
        LOWER(regexp_replace(
          TRIM(regexp_replace(COALESCE(l.name, ''), '(?:,\s*|\s+)(?:jr\.?|sr\.?|ii|iii|iv|v)$', '', 'i')),
          '\s+', ' ', 'g'
        )) AS leg_clean_name,
        LOWER(NULLIF(regexp_replace(TRIM(COALESCE(l.last_name, '')), '\s+', ' ', 'g'), '')) AS leg_last,
        LOWER(NULLIF(regexp_replace(TRIM(COALESCE(l.first_name, '')), '\s+', ' ', 'g'), '')) AS leg_first,
        LOWER(NULLIF(regexp_replace(TRIM(COALESCE(l.nickname, '')), '\s+', ' ', 'g'), '')) AS leg_nick
      FROM public.legislation_legislators l
      WHERE l.chamber = v_effective_chamber
        AND NULLIF(ltrim(l.district, '0'), '') = v_effective_district
        AND (
          v_trimmed_os_id IS NULL
          OR l.openstates_person_id IS NULL
          OR l.openstates_person_id = v_trimmed_os_id
        )
    ) c
    CROSS JOIN LATERAL (
      SELECT
        CASE
          WHEN v_lower_parsed_last IS NOT NULL THEN v_lower_parsed_first
          WHEN v_lower_clean IS NOT NULL
               AND c.leg_last IS NOT NULL
               AND RIGHT(v_lower_clean, length(c.leg_last) + 1) = ' ' || c.leg_last
            THEN NULLIF(TRIM(LEFT(v_lower_clean, length(v_lower_clean) - length(c.leg_last) - 1)), '')
          ELSE NULL
        END AS cand_first
    ) f
    WHERE (
      -- Case A: Parsed surname ("Last (Dist), First", "Last, First", "Last (Dist)")
      (
        v_lower_parsed_last IS NOT NULL
        AND (
          c.leg_last = v_lower_parsed_last
          OR c.leg_clean_name = v_lower_parsed_last
          OR RIGHT(c.leg_clean_name, length(v_lower_parsed_last) + 1) = ' ' || v_lower_parsed_last
        )
        AND (
          f.cand_first IS NULL
          OR c.leg_first = f.cand_first
          OR c.leg_nick = f.cand_first
          OR LEFT(c.leg_clean_name, length(f.cand_first) + 1) = f.cand_first || ' '
          OR (c.leg_first IS NOT NULL AND LEFT(f.cand_first, length(c.leg_first) + 1) = c.leg_first || ' ')
          OR (c.leg_nick IS NOT NULL AND LEFT(f.cand_first, length(c.leg_nick) + 1) = c.leg_nick || ' ')
        )
      )
      OR
      -- Case B: Unparsed name ("First Last", "First Last, Jr.", bare "Last")
      (
        v_lower_parsed_last IS NULL
        AND v_lower_clean IS NOT NULL
        AND (
          c.leg_clean_name = v_lower_clean
          OR (
            c.leg_last IS NOT NULL
            AND (
              v_lower_clean = c.leg_last
              OR RIGHT(v_lower_clean, length(c.leg_last) + 1) = ' ' || c.leg_last
            )
            AND (
              f.cand_first IS NULL
              OR c.leg_first = f.cand_first
              OR c.leg_nick = f.cand_first
              OR LEFT(c.leg_clean_name, length(f.cand_first) + 1) = f.cand_first || ' '
              OR (c.leg_first IS NOT NULL AND LEFT(f.cand_first, length(c.leg_first) + 1) = c.leg_first || ' ')
              OR (c.leg_nick IS NOT NULL AND LEFT(f.cand_first, length(c.leg_nick) + 1) = c.leg_nick || ' ')
            )
          )
        )
      )
    )
    ORDER BY
      (v_expected_term IS NOT NULL AND c.session_term = v_expected_term) DESC,
      c.is_current DESC NULLS LAST,
      c.updated_at DESC
    LIMIT 1;
    IF v_legislator_id IS NOT NULL THEN
      RETURN v_legislator_id;
    END IF;
  END IF;

  -- Priority 3: Exact name match (raw "First Last", suffix-stripped "First Last",
  -- reconstructed "First Last", or first_name + last_name), guarded by
  -- non-conflicting person ID & district.
  SELECT l.id INTO v_legislator_id
  FROM public.legislation_legislators l
  WHERE (
      LOWER(TRIM(l.name)) = LOWER(v_trimmed_name)
      OR (v_lower_clean IS NOT NULL AND LOWER(TRIM(l.name)) = v_lower_clean)
      OR (v_reconstructed_name IS NOT NULL AND LOWER(TRIM(l.name)) = LOWER(v_reconstructed_name))
      OR (
        v_lower_parsed_first IS NOT NULL
        AND v_lower_parsed_last IS NOT NULL
        AND LOWER(TRIM(COALESCE(l.first_name, ''))) = v_lower_parsed_first
        AND LOWER(TRIM(COALESCE(l.last_name, ''))) = v_lower_parsed_last
      )
    )
    AND (
      v_trimmed_os_id IS NULL
      OR l.openstates_person_id IS NULL
      OR l.openstates_person_id = v_trimmed_os_id
    )
    AND (
      v_effective_district IS NULL
      OR NULLIF(ltrim(l.district, '0'), '') = v_effective_district
    )
  ORDER BY
    (v_effective_chamber IS NOT NULL AND l.chamber = v_effective_chamber) DESC,
    (v_expected_term IS NOT NULL AND l.session_term = v_expected_term) DESC,
    l.is_current DESC NULLS LAST,
    l.updated_at DESC
  LIMIT 1;

  RETURN v_legislator_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.resolve_sponsor_legislator_id(uuid, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.resolve_sponsor_legislator_id(uuid, text, text, text, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.link_bill_sponsor_to_legislator()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_reconstructed_name text;
  v_match text[];
BEGIN
  IF NEW.entity_type = 'person' AND NEW.legislator_id IS NULL THEN
    NEW.legislator_id := public.resolve_sponsor_legislator_id(
      NEW.bill_id,
      NEW.openstates_person_id,
      NEW.name,
      NEW.chamber,
      NEW.district
    );
  END IF;

  -- Auto-populate linked_member_id from the matched legislator
  IF NEW.legislator_id IS NOT NULL AND NEW.linked_member_id IS NULL THEN
    SELECT linked_member_id INTO NEW.linked_member_id
    FROM public.legislation_legislators
    WHERE id = NEW.legislator_id
      AND linked_member_id IS NOT NULL;
  END IF;

  -- Fallback: match linked_member_id directly by name (raw or reconstructed "First Last")
  IF NEW.linked_member_id IS NULL AND NEW.entity_type = 'person' AND NEW.name IS NOT NULL THEN
    v_match := regexp_match(TRIM(NEW.name), '^\s*([^,(]+?)(?:\s*\(\d+\))?\s*,\s*(.+?)\s*$');
    IF v_match IS NOT NULL AND TRIM(v_match[2]) !~* '^(jr\.?|sr\.?|ii|iii|iv|v)$' THEN
      v_reconstructed_name := TRIM(v_match[2]) || ' ' || TRIM(v_match[1]);
    END IF;

    SELECT id INTO NEW.linked_member_id
    FROM public.members
    WHERE LOWER(TRIM(name)) = LOWER(TRIM(NEW.name))
       OR (v_reconstructed_name IS NOT NULL AND LOWER(TRIM(name)) = LOWER(v_reconstructed_name))
    LIMIT 1;
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.link_bill_sponsor_to_legislator() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.link_bill_sponsor_to_legislator() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.link_sponsors_to_legislators()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  linked_count INT;
BEGIN
  WITH matches AS (
    SELECT
      lbs.id,
      public.resolve_sponsor_legislator_id(
        lbs.bill_id,
        lbs.openstates_person_id,
        lbs.name,
        lbs.chamber,
        lbs.district
      ) AS matched_legislator_id
    FROM public.legislation_bill_sponsors lbs
    WHERE lbs.legislator_id IS NULL
      AND lbs.entity_type = 'person'
  )
  UPDATE public.legislation_bill_sponsors lbs
  SET legislator_id = m.matched_legislator_id
  FROM matches m
  WHERE lbs.id = m.id
    AND m.matched_legislator_id IS NOT NULL;

  GET DIAGNOSTICS linked_count = ROW_COUNT;

  -- Mark bills as sponsor-linked when no OpenStates-identified unlinked sponsors remain
  UPDATE public.legislation_bill_sync_status bss
  SET
    needs_sponsor_link = FALSE,
    last_sponsor_link_at = NOW(),
    updated_at = NOW()
  WHERE needs_sponsor_link = TRUE
    AND NOT EXISTS (
      SELECT 1 FROM public.legislation_bill_sponsors lbs
      WHERE lbs.bill_id = bss.bill_id
        AND lbs.legislator_id IS NULL
        AND lbs.openstates_person_id IS NOT NULL
    );

  RETURN linked_count;
END;
$function$;

REVOKE ALL ON FUNCTION public.link_sponsors_to_legislators() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.link_sponsors_to_legislators() TO service_role;

-- One-time idempotent re-link pass (links the 46 unlinked 2026 Senate rows;
-- leaves 'Ethics Committee' NULL; returns 0 on subsequent runs).
SELECT public.link_sponsors_to_legislators();

-- ============================================================================
-- F5: Cron & Bulk-Insert Trigger Safety
-- ============================================================================

-- 1. Remove per-row HTTP firehose trigger and orphaned function on
--    legislation_tracked_bills. Bulk-inserting 1,000+ 2027 pre-filed bills
--    would otherwise fire 1,000+ concurrent pg_net POSTs. New bills are
--    already enqueued in legislation_bill_sync_status by
--    trg_create_bill_sync_status and processed in rate-limited batches by
--    pg_cron jobs extract-bill-text-batch-catchup (#72) and
--    legislation-orchestrator (#24).
DROP TRIGGER IF EXISTS trg_extract_bill_text_on_insert ON public.legislation_tracked_bills;
DROP FUNCTION IF EXISTS public.trigger_extract_bill_text_on_insert();

-- 2. Update pg_cron job 'extract-bill-text-batch-catchup' (#72) from session
--    '2026' to '2027' via cron.alter_job + replace(), preserving its existing
--    Vault service_role_key wrapper verbatim and remaining 100% idempotent.
DO $cron$
DECLARE
  v_jobid bigint;
  v_cmd   text;
BEGIN
  SELECT jobid, command
    INTO v_jobid, v_cmd
    FROM cron.job
   WHERE jobname = 'extract-bill-text-batch-catchup';

  IF v_jobid IS NOT NULL AND position('''session'', ''2026''' in v_cmd) > 0 THEN
    PERFORM cron.alter_job(
      v_jobid,
      command := replace(v_cmd, '''session'', ''2026''', '''session'', ''2027''')
    );
  END IF;
END
$cron$;

-- ============================================================================
-- Final Statistics Refresh
-- ============================================================================
SELECT public.refresh_legislation_statistics();

COMMIT;
