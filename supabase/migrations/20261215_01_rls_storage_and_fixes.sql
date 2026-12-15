-- 20261215_01_rls_storage_and_fixes.sql
-- Fixes verified RLS/storage/RPC/schema defects uncovered in the 2026-12-15 audit:
--   1. Storage RLS bypass: converts audit_archive_no_authenticated_{insert,update,delete}
--      from PERMISSIVE to RESTRICTIVE, adds scoped member-events upload/delete on `events`,
--      and replaces accidental `{public}` write policies on `member-photos`,
--      `legislator-photos`, and `listmonk-media` with properly scoped staff/owner/service_role policies.
--   2. Missing `is_staff()` SELECT policies on `votes`, `job_analytics_events`,
--      `job_member_interactions`, `hanaway_campaign_tracking`, `knowledge_usage_log`,
--      and `slack_token_rotation_log` (restoring CRM screens and security_invoker views).
--   3. Missing `is_staff()` write policies on `legislation_bill_actions`,
--      `legislation_bill_votes`, `knowledge_table_config`, and `job_notification_log`.
--   4. Fixes `public.find_or_create_subscriber_by_phone` 409 unique-email violation
--      by checking placeholder/resolved email before insert and handling ON CONFLICT (email).
--   5. Creates missing `public.ai_feedback` table with indexes and RLS.
--   6. Enables safe session-linking UPDATEs on `form_analytics` and `form_field_analytics`
--      using column-scoped `anon` privileges and a 2-hour unlinked-row window.

BEGIN;

-- ============================================================================
-- 1. storage.objects: fix audit-archive RESTRICTIVE bypass + tighten {public} writes
-- ============================================================================

-- 1a. Convert audit_archive_no_authenticated_* from PERMISSIVE to RESTRICTIVE
DROP POLICY IF EXISTS "audit_archive_no_authenticated_insert" ON storage.objects;
CREATE POLICY "audit_archive_no_authenticated_insert"
  ON storage.objects
  AS RESTRICTIVE
  FOR INSERT
  TO authenticated
  WITH CHECK (bucket_id <> 'audit-archive'::text);

DROP POLICY IF EXISTS "audit_archive_no_authenticated_update" ON storage.objects;
CREATE POLICY "audit_archive_no_authenticated_update"
  ON storage.objects
  AS RESTRICTIVE
  FOR UPDATE
  TO authenticated
  USING (bucket_id <> 'audit-archive'::text)
  WITH CHECK (bucket_id <> 'audit-archive'::text);

DROP POLICY IF EXISTS "audit_archive_no_authenticated_delete" ON storage.objects;
CREATE POLICY "audit_archive_no_authenticated_delete"
  ON storage.objects
  AS RESTRICTIVE
  FOR DELETE
  TO authenticated
  USING (bucket_id <> 'audit-archive'::text);

-- 1b. Preserve authenticated member portal event image uploads under events/member-events/<member_id>-*
DROP POLICY IF EXISTS "events_member_submissions_insert" ON storage.objects;
CREATE POLICY "events_member_submissions_insert"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'events'::text
    AND name LIKE 'member-events/' || (
      SELECT m.id::text
      FROM public.members m
      WHERE m.user_id = (SELECT auth.uid())
      LIMIT 1
    ) || '-%'
  );

DROP POLICY IF EXISTS "events_member_submissions_delete" ON storage.objects;
CREATE POLICY "events_member_submissions_delete"
  ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'events'::text
    AND name LIKE 'member-events/' || (
      SELECT m.id::text
      FROM public.members m
      WHERE m.user_id = (SELECT auth.uid())
      LIMIT 1
    ) || '-%'
  );

-- 1c. Tighten member-photos: remove {public} write policies, add staff + own profile-photos/ policies
DROP POLICY IF EXISTS "Service role uploads to member-photos" ON storage.objects;
CREATE POLICY "Service role uploads to member-photos"
  ON storage.objects
  FOR INSERT
  TO service_role
  WITH CHECK (bucket_id = 'member-photos'::text);

DROP POLICY IF EXISTS "Service role updates to member-photos" ON storage.objects;
CREATE POLICY "Service role updates to member-photos"
  ON storage.objects
  FOR UPDATE
  TO service_role
  USING (bucket_id = 'member-photos'::text)
  WITH CHECK (bucket_id = 'member-photos'::text);

DROP POLICY IF EXISTS "member_photos_insert_staff" ON storage.objects;
CREATE POLICY "member_photos_insert_staff"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (bucket_id = 'member-photos'::text AND (SELECT public.is_staff()));

DROP POLICY IF EXISTS "member_photos_update_staff" ON storage.objects;
CREATE POLICY "member_photos_update_staff"
  ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (bucket_id = 'member-photos'::text AND (SELECT public.is_staff()))
  WITH CHECK (bucket_id = 'member-photos'::text AND (SELECT public.is_staff()));

DROP POLICY IF EXISTS "member_photos_delete_staff" ON storage.objects;
CREATE POLICY "member_photos_delete_staff"
  ON storage.objects
  FOR DELETE
  TO authenticated
  USING (bucket_id = 'member-photos'::text AND (SELECT public.is_staff()));

DROP POLICY IF EXISTS "member_photos_insert_own_profile" ON storage.objects;
CREATE POLICY "member_photos_insert_own_profile"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'member-photos'::text
    AND name LIKE 'profile-photos/' || (
      SELECT m.id::text
      FROM public.members m
      WHERE m.user_id = (SELECT auth.uid())
      LIMIT 1
    ) || '_%'
  );

DROP POLICY IF EXISTS "member_photos_update_own_profile" ON storage.objects;
CREATE POLICY "member_photos_update_own_profile"
  ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'member-photos'::text
    AND name LIKE 'profile-photos/' || (
      SELECT m.id::text
      FROM public.members m
      WHERE m.user_id = (SELECT auth.uid())
      LIMIT 1
    ) || '_%'
  )
  WITH CHECK (
    bucket_id = 'member-photos'::text
    AND name LIKE 'profile-photos/' || (
      SELECT m.id::text
      FROM public.members m
      WHERE m.user_id = (SELECT auth.uid())
      LIMIT 1
    ) || '_%'
  );

-- 1d. Tighten legislator-photos: replace {public} write policies with service_role + staff
DROP POLICY IF EXISTS "Allow authenticated updates" ON storage.objects;
DROP POLICY IF EXISTS "Service upload legislator photos" ON storage.objects;
CREATE POLICY "Service upload legislator photos"
  ON storage.objects
  FOR INSERT
  TO service_role
  WITH CHECK (bucket_id = 'legislator-photos'::text);

DROP POLICY IF EXISTS "Service update legislator photos" ON storage.objects;
CREATE POLICY "Service update legislator photos"
  ON storage.objects
  FOR UPDATE
  TO service_role
  USING (bucket_id = 'legislator-photos'::text)
  WITH CHECK (bucket_id = 'legislator-photos'::text);

DROP POLICY IF EXISTS "legislator_photos_insert_staff" ON storage.objects;
CREATE POLICY "legislator_photos_insert_staff"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (bucket_id = 'legislator-photos'::text AND (SELECT public.is_staff()));

DROP POLICY IF EXISTS "legislator_photos_update_staff" ON storage.objects;
CREATE POLICY "legislator_photos_update_staff"
  ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (bucket_id = 'legislator-photos'::text AND (SELECT public.is_staff()))
  WITH CHECK (bucket_id = 'legislator-photos'::text AND (SELECT public.is_staff()));

DROP POLICY IF EXISTS "legislator_photos_delete_staff" ON storage.objects;
CREATE POLICY "legislator_photos_delete_staff"
  ON storage.objects
  FOR DELETE
  TO authenticated
  USING (bucket_id = 'legislator-photos'::text AND (SELECT public.is_staff()));

-- 1e. Tighten listmonk-media: replace {public} write policies with staff-only writes
DROP POLICY IF EXISTS "Allow public uploads" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated users can upload to listmonk media" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated users can update listmonk media" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated users can delete from listmonk media" ON storage.objects;

DROP POLICY IF EXISTS "listmonk_media_insert_staff" ON storage.objects;
CREATE POLICY "listmonk_media_insert_staff"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (bucket_id = 'listmonk-media'::text AND (SELECT public.is_staff()));

DROP POLICY IF EXISTS "listmonk_media_update_staff" ON storage.objects;
CREATE POLICY "listmonk_media_update_staff"
  ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (bucket_id = 'listmonk-media'::text AND (SELECT public.is_staff()))
  WITH CHECK (bucket_id = 'listmonk-media'::text AND (SELECT public.is_staff()));

DROP POLICY IF EXISTS "listmonk_media_delete_staff" ON storage.objects;
CREATE POLICY "listmonk_media_delete_staff"
  ON storage.objects
  FOR DELETE
  TO authenticated
  USING (bucket_id = 'listmonk-media'::text AND (SELECT public.is_staff()));

-- ============================================================================
-- 2. Missing is_staff() SELECT RLS policies (restores CRM screens & invoker views)
-- ============================================================================

DROP POLICY IF EXISTS "votes_select_staff" ON public.votes;
CREATE POLICY "votes_select_staff"
  ON public.votes
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "job_analytics_events_select_staff" ON public.job_analytics_events;
CREATE POLICY "job_analytics_events_select_staff"
  ON public.job_analytics_events
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "job_member_interactions_select_staff" ON public.job_member_interactions;
CREATE POLICY "job_member_interactions_select_staff"
  ON public.job_member_interactions
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "hanaway_campaign_tracking_select_staff" ON public.hanaway_campaign_tracking;
CREATE POLICY "hanaway_campaign_tracking_select_staff"
  ON public.hanaway_campaign_tracking
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "knowledge_usage_log_select_staff" ON public.knowledge_usage_log;
CREATE POLICY "knowledge_usage_log_select_staff"
  ON public.knowledge_usage_log
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "slack_token_rotation_log_select_staff" ON public.slack_token_rotation_log;
CREATE POLICY "slack_token_rotation_log_select_staff"
  ON public.slack_token_rotation_log
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_staff()));

-- ============================================================================
-- 3. Missing is_staff() write RLS policies for CRM actions
-- ============================================================================

DROP POLICY IF EXISTS "legislation_bill_actions_update_staff" ON public.legislation_bill_actions;
CREATE POLICY "legislation_bill_actions_update_staff"
  ON public.legislation_bill_actions
  FOR UPDATE
  TO authenticated
  USING ((SELECT public.is_staff()))
  WITH CHECK ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "legislation_bill_votes_update_staff" ON public.legislation_bill_votes;
CREATE POLICY "legislation_bill_votes_update_staff"
  ON public.legislation_bill_votes
  FOR UPDATE
  TO authenticated
  USING ((SELECT public.is_staff()))
  WITH CHECK ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "knowledge_table_config_update_staff" ON public.knowledge_table_config;
CREATE POLICY "knowledge_table_config_update_staff"
  ON public.knowledge_table_config
  FOR UPDATE
  TO authenticated
  USING ((SELECT public.is_staff()))
  WITH CHECK ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "job_notification_log_insert_staff" ON public.job_notification_log;
CREATE POLICY "job_notification_log_insert_staff"
  ON public.job_notification_log
  FOR INSERT
  TO authenticated
  WITH CHECK ((SELECT public.is_staff()));

-- ============================================================================
-- 4. Fix public.find_or_create_subscriber_by_phone 409 unique-email collision
-- ============================================================================

CREATE OR REPLACE FUNCTION public.find_or_create_subscriber_by_phone(
  p_phone text,
  p_phone_e164 text,
  p_source text DEFAULT 'form'::text
)
RETURNS TABLE(
  subscriber_id uuid,
  member_id uuid,
  donor_id uuid,
  is_new boolean,
  name text,
  email text,
  zip_code text,
  address text,
  city text,
  state text,
  source_type text
)
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
DECLARE
  v_subscriber RECORD;
  v_member RECORD;
  v_donor RECORD;
  v_attendee RECORD;
  v_found_subscriber_id UUID;
  v_found_member_id UUID;
  v_found_donor_id UUID;
  v_is_new BOOLEAN := FALSE;
  v_name TEXT;
  v_email TEXT;
  v_zip_code TEXT;
  v_address TEXT;
  v_city TEXT;
  v_state TEXT;
  v_source TEXT;
  v_phone_digits TEXT;
  v_placeholder_email TEXT;
BEGIN
  -- Normalize phone to just digits for comparison
  v_phone_digits := REGEXP_REPLACE(p_phone_e164, '[^0-9]', '', 'g');
  IF LENGTH(v_phone_digits) = 11 AND v_phone_digits LIKE '1%' THEN
    v_phone_digits := SUBSTRING(v_phone_digits FROM 2);
  END IF;
  v_placeholder_email := public.generate_placeholder_email(p_phone_e164);

  -- Search in MEMBERS table first (highest priority)
  SELECT * INTO v_member
  FROM public.members
  WHERE phone_e164 = p_phone_e164
     OR phone = p_phone
     OR phone = p_phone_e164
     OR phone = v_phone_digits
     OR phone_e164 = p_phone
  LIMIT 1;

  IF FOUND THEN
    v_found_member_id := v_member.id;
    v_name := v_member.name;
    v_email := v_member.email;
    v_address := v_member.address;
    v_source := 'member';

    SELECT * INTO v_subscriber
    FROM public.subscribers
    WHERE public.subscribers.member_id = v_member.id
       OR (v_member.email IS NOT NULL AND public.subscribers.email = v_member.email)
       OR public.subscribers.email = v_placeholder_email
    ORDER BY (public.subscribers.email = v_placeholder_email) ASC, created_at ASC
    LIMIT 1;

    IF FOUND THEN
      v_found_subscriber_id := v_subscriber.id;
      v_zip_code := v_subscriber.zip_code;
      v_city := v_subscriber.city;
      v_state := v_subscriber.state;
      v_address := COALESCE(v_address, v_subscriber.address);
    END IF;
  END IF;

  -- Search in SUBSCRIBERS table by phone OR placeholder email (prefer real email over placeholder)
  IF v_found_subscriber_id IS NULL THEN
    SELECT * INTO v_subscriber
    FROM public.subscribers
    WHERE phone_e164 = p_phone_e164
       OR phone = p_phone
       OR phone = p_phone_e164
       OR phone = v_phone_digits
       OR phone_e164 = p_phone
       OR public.subscribers.email = v_placeholder_email
    ORDER BY (public.subscribers.email = v_placeholder_email) ASC, created_at ASC
    LIMIT 1;

    IF FOUND THEN
      v_found_subscriber_id := v_subscriber.id;
      v_found_member_id := COALESCE(v_found_member_id, v_subscriber.member_id);
      v_found_donor_id := v_subscriber.donor_id;
      v_name := COALESCE(v_name, v_subscriber.name);
      v_email := COALESCE(v_email, v_subscriber.email);
      v_zip_code := COALESCE(v_zip_code, v_subscriber.zip_code);
      v_address := COALESCE(v_address, v_subscriber.address);
      v_city := COALESCE(v_city, v_subscriber.city);
      v_state := COALESCE(v_state, v_subscriber.state);
      v_source := COALESCE(v_source, 'subscriber');
    END IF;
  END IF;

  -- Search in DONORS table
  IF v_found_subscriber_id IS NULL AND v_found_member_id IS NULL THEN
    SELECT * INTO v_donor
    FROM public.donors
    WHERE phone_e164 = p_phone_e164
       OR phone = p_phone
       OR phone = p_phone_e164
       OR phone = v_phone_digits
       OR phone_e164 = p_phone
    LIMIT 1;

    IF FOUND THEN
      v_found_donor_id := v_donor.id;
      v_found_member_id := v_donor.member_id;
      v_name := COALESCE(v_name, v_donor.name);
      v_email := COALESCE(v_email, v_donor.email);
      v_zip_code := COALESCE(v_zip_code, v_donor.zip_code);
      v_address := COALESCE(v_address, v_donor.address);
      v_city := COALESCE(v_city, v_donor.city);
      v_state := COALESCE(v_state, v_donor.state);
      v_source := COALESCE(v_source, 'donor');
    END IF;
  END IF;

  -- Search in EVENT_ATTENDEES table
  IF v_found_subscriber_id IS NULL AND v_found_member_id IS NULL AND v_found_donor_id IS NULL THEN
    SELECT * INTO v_attendee
    FROM public.event_attendees
    WHERE guest_phone = p_phone
       OR guest_phone = p_phone_e164
       OR guest_phone = v_phone_digits
    LIMIT 1;

    IF FOUND THEN
      v_found_member_id := v_attendee.member_id;
      v_name := COALESCE(v_name, v_attendee.guest_name);
      v_email := COALESCE(v_email, v_attendee.guest_email);
      v_zip_code := COALESCE(v_zip_code, v_attendee.zip);
      v_address := COALESCE(v_address, v_attendee.address);
      v_city := COALESCE(v_city, v_attendee.city);
      v_state := COALESCE(v_state, v_attendee.state);
      v_source := COALESCE(v_source, 'event_attendee');
    END IF;
  END IF;

  -- If a donor/attendee match resolved an email, check whether a subscriber already holds it
  IF v_found_subscriber_id IS NULL AND v_email IS NOT NULL THEN
    SELECT * INTO v_subscriber
    FROM public.subscribers
    WHERE public.subscribers.email = v_email
    LIMIT 1;

    IF FOUND THEN
      v_found_subscriber_id := v_subscriber.id;
      v_found_member_id := COALESCE(v_found_member_id, v_subscriber.member_id);
      v_found_donor_id := COALESCE(v_found_donor_id, v_subscriber.donor_id);
      v_zip_code := COALESCE(v_zip_code, v_subscriber.zip_code);
      v_address := COALESCE(v_address, v_subscriber.address);
      v_city := COALESCE(v_city, v_subscriber.city);
      v_state := COALESCE(v_state, v_subscriber.state);
      v_source := COALESCE(v_source, 'subscriber');
    END IF;
  END IF;

  -- If still no subscriber found, create one safely with ON CONFLICT (email) DO NOTHING
  IF v_found_subscriber_id IS NULL THEN
    IF v_name IS NULL THEN
      v_name := 'Pending ' || p_phone_e164;
    END IF;

    IF v_email IS NULL THEN
      v_email := v_placeholder_email;
    END IF;

    INSERT INTO public.subscribers (
      name,
      email,
      phone,
      phone_e164,
      zip_code,
      address,
      city,
      state,
      member_id,
      donor_id,
      source,
      subscription_status,
      optin_date
    ) VALUES (
      v_name,
      v_email,
      p_phone,
      p_phone_e164,
      v_zip_code,
      v_address,
      v_city,
      v_state,
      v_found_member_id,
      v_found_donor_id,
      p_source,
      'pending',
      NOW()
    )
    ON CONFLICT (email) DO NOTHING
    RETURNING id INTO v_found_subscriber_id;

    IF v_found_subscriber_id IS NOT NULL THEN
      v_is_new := TRUE;
      v_source := 'new';
    ELSE
      -- Concurrent insert or pre-existing email row: fetch and return it without failing 23505
      SELECT * INTO v_subscriber
      FROM public.subscribers
      WHERE public.subscribers.email = v_email
      LIMIT 1;

      IF FOUND THEN
        v_found_subscriber_id := v_subscriber.id;
        v_found_member_id := COALESCE(v_found_member_id, v_subscriber.member_id);
        v_found_donor_id := COALESCE(v_found_donor_id, v_subscriber.donor_id);
        v_name := COALESCE(v_subscriber.name, v_name);
        v_zip_code := COALESCE(v_zip_code, v_subscriber.zip_code);
        v_address := COALESCE(v_address, v_subscriber.address);
        v_city := COALESCE(v_city, v_subscriber.city);
        v_state := COALESCE(v_state, v_subscriber.state);
        v_is_new := FALSE;
        v_source := COALESCE(v_source, 'subscriber');
      END IF;
    END IF;
  END IF;

  RETURN QUERY SELECT
    v_found_subscriber_id,
    v_found_member_id,
    v_found_donor_id,
    v_is_new,
    v_name,
    v_email,
    v_zip_code,
    v_address,
    v_city,
    v_state,
    v_source;
END;
$function$;

-- ============================================================================
-- 5. Create missing public.ai_feedback table (used by CRM AI Assistant)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.ai_feedback (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  session_id uuid REFERENCES public.knowledge_chat_sessions(id) ON DELETE SET NULL,
  message_id text,
  user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  query text NOT NULL,
  response text NOT NULL,
  sources_used jsonb,
  feedback_type text NOT NULL CHECK (feedback_type IN ('positive', 'negative', 'regenerate')),
  feedback_score double precision NOT NULL DEFAULT 0.0,
  feedback_comment text
);

CREATE INDEX IF NOT EXISTS idx_ai_feedback_user_id ON public.ai_feedback (user_id);
CREATE INDEX IF NOT EXISTS idx_ai_feedback_session_id ON public.ai_feedback (session_id);
CREATE INDEX IF NOT EXISTS idx_ai_feedback_created_at ON public.ai_feedback (created_at DESC);

ALTER TABLE public.ai_feedback ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.ai_feedback FROM PUBLIC, anon;
GRANT SELECT, INSERT ON TABLE public.ai_feedback TO authenticated;
GRANT ALL ON TABLE public.ai_feedback TO service_role;

DROP POLICY IF EXISTS "ai_feedback_insert_own" ON public.ai_feedback;
CREATE POLICY "ai_feedback_insert_own"
  ON public.ai_feedback
  FOR INSERT
  TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "ai_feedback_select_own" ON public.ai_feedback;
CREATE POLICY "ai_feedback_select_own"
  ON public.ai_feedback
  FOR SELECT
  TO authenticated
  USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "ai_feedback_select_staff" ON public.ai_feedback;
CREATE POLICY "ai_feedback_select_staff"
  ON public.ai_feedback
  FOR SELECT
  TO authenticated
  USING ((SELECT public.is_staff()));

DROP POLICY IF EXISTS "ai_feedback_service_all" ON public.ai_feedback;
CREATE POLICY "ai_feedback_service_all"
  ON public.ai_feedback
  FOR ALL
  TO service_role
  USING (true)
  WITH CHECK (true);

-- ============================================================================
-- 6. Safe session-linking UPDATEs on form_analytics & form_field_analytics
-- ============================================================================
-- Restrict `anon` to only the 4 linking columns (never exposing ip_address,
-- user_agent, referrer, metadata, etc.) and only allow linking unlinked rows
-- created within the last 2 hours that carry a non-null session_token.

REVOKE SELECT, UPDATE ON public.form_analytics FROM anon;
GRANT SELECT (form_id, session_token, member_id, vote_id) ON public.form_analytics TO anon;
GRANT UPDATE (member_id, vote_id) ON public.form_analytics TO anon;

DROP POLICY IF EXISTS "form_analytics_anon_select_unlinked_session" ON public.form_analytics;
CREATE POLICY "form_analytics_anon_select_unlinked_session"
  ON public.form_analytics
  FOR SELECT
  TO anon
  USING (
    session_token IS NOT NULL
    AND created_at > now() - interval '2 hours'
  );

DROP POLICY IF EXISTS "form_analytics_link_unlinked_session" ON public.form_analytics;
CREATE POLICY "form_analytics_link_unlinked_session"
  ON public.form_analytics
  FOR UPDATE
  TO anon, authenticated
  USING (
    session_token IS NOT NULL
    AND created_at > now() - interval '2 hours'
    AND (member_id IS NULL OR vote_id IS NULL)
  )
  WITH CHECK (
    session_token IS NOT NULL
    AND created_at > now() - interval '2 hours'
    AND (member_id IS NOT NULL OR vote_id IS NOT NULL)
  );

REVOKE SELECT, UPDATE ON public.form_field_analytics FROM anon;
GRANT SELECT (form_id, session_token, member_id, vote_id) ON public.form_field_analytics TO anon;
GRANT UPDATE (member_id, vote_id) ON public.form_field_analytics TO anon;

DROP POLICY IF EXISTS "form_field_analytics_anon_select_unlinked_session" ON public.form_field_analytics;
CREATE POLICY "form_field_analytics_anon_select_unlinked_session"
  ON public.form_field_analytics
  FOR SELECT
  TO anon
  USING (
    session_token IS NOT NULL
    AND created_at > now() - interval '2 hours'
  );

DROP POLICY IF EXISTS "form_field_analytics_link_unlinked_session" ON public.form_field_analytics;
CREATE POLICY "form_field_analytics_link_unlinked_session"
  ON public.form_field_analytics
  FOR UPDATE
  TO anon, authenticated
  USING (
    session_token IS NOT NULL
    AND created_at > now() - interval '2 hours'
    AND (member_id IS NULL OR vote_id IS NULL)
  )
  WITH CHECK (
    session_token IS NOT NULL
    AND created_at > now() - interval '2 hours'
    AND (member_id IS NOT NULL OR vote_id IS NOT NULL)
  );

COMMIT;
