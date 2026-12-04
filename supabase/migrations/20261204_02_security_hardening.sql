-- 20261204_02_security_hardening.sql
-- Hardens MoYD Supabase security & performance advisors:
--   1. Enables RLS & revokes direct anon/authenticated grants on all public.audit_log_* partitions
--      and updates public.fn_create_audit_log_partition() so future monthly partitions inherit RLS.
--   2. Switches all 25 public views from SECURITY DEFINER to security_invoker = true and revokes anon grants.
--   3. Revokes EXECUTE from PUBLIC/anon (and authenticated where internal/trigger-only) on 105 SECURITY DEFINER
--      functions while preserving the 7 intentionally public/pre-auth RPCs and 14 authenticated CRM RPCs.
--   4. Drops 3 exact redundant duplicate UNIQUE constraints/indexes.

BEGIN;

-- ============================================================================
-- 1. audit_log parent & monthly partitions: RLS + grants + partition creator
-- ============================================================================
REVOKE ALL ON TABLE public.audit_log FROM anon;

DO $$
DECLARE
    v_part text;
BEGIN
    FOR v_part IN
        SELECT c.relname
        FROM pg_inherits i
        JOIN pg_class c ON c.oid = i.inhrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE i.inhparent = 'public.audit_log'::regclass
          AND n.nspname = 'public'
        ORDER BY c.relname
    LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', v_part);
        EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, anon, authenticated;', v_part);
        EXECUTE format('GRANT ALL ON TABLE public.%I TO service_role;', v_part);
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.fn_create_audit_log_partition(p_month date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_start   date := date_trunc('month', p_month)::date;
    v_end     date := (date_trunc('month', p_month) + interval '1 month')::date;
    v_part    text := format('audit_log_%s', to_char(v_start, 'YYYY_MM'));
    v_exists  boolean;
    v_in_pub  boolean;
BEGIN
    SELECT EXISTS (
        SELECT 1
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public' AND c.relname = v_part
    ) INTO v_exists;

    IF NOT v_exists THEN
        EXECUTE format(
            'CREATE TABLE public.%I PARTITION OF public.audit_log FOR VALUES FROM (%L) TO (%L);',
            v_part, v_start::timestamptz, v_end::timestamptz
        );
    END IF;

    -- Always enforce RLS and restrict direct partition privileges (parent table RLS governs reads).
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', v_part);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, anon, authenticated;', v_part);
    EXECUTE format('GRANT ALL ON TABLE public.%I TO service_role;', v_part);

    -- Ensure partition is in supabase_realtime publication (idempotent).
    SELECT EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = v_part
    ) INTO v_in_pub;

    IF NOT v_in_pub THEN
        EXECUTE format(
            'ALTER PUBLICATION supabase_realtime ADD TABLE public.%I;', v_part
        );
    END IF;
END;
$function$;

-- ============================================================================
-- 2. All 25 security_definer_view views -> security_invoker = true + revoke anon
-- ============================================================================
ALTER VIEW public.dashboard_metrics SET (security_invoker = true);
REVOKE ALL ON public.dashboard_metrics FROM anon;
ALTER VIEW public.email_campaign_summary SET (security_invoker = true);
REVOKE ALL ON public.email_campaign_summary FROM anon;
ALTER VIEW public.event_analytics_summary SET (security_invoker = true);
REVOKE ALL ON public.event_analytics_summary FROM anon;
ALTER VIEW public.hanaway_campaign_daily_metrics SET (security_invoker = true);
REVOKE ALL ON public.hanaway_campaign_daily_metrics FROM anon;
ALTER VIEW public.hanaway_campaign_stats SET (security_invoker = true);
REVOKE ALL ON public.hanaway_campaign_stats FROM anon;
ALTER VIEW public.hanaway_shortcut_stats SET (security_invoker = true);
REVOKE ALL ON public.hanaway_shortcut_stats FROM anon;
ALTER VIEW public.legislation_sync_dashboard SET (security_invoker = true);
REVOKE ALL ON public.legislation_sync_dashboard FROM anon;
ALTER VIEW public.subscriber_campaign_history SET (security_invoker = true);
REVOKE ALL ON public.subscriber_campaign_history FROM anon;
ALTER VIEW public.v_ai_batch_status SET (security_invoker = true);
REVOKE ALL ON public.v_ai_batch_status FROM anon;
ALTER VIEW public.v_bill_ai_status SET (security_invoker = true);
REVOKE ALL ON public.v_bill_ai_status FROM anon;
ALTER VIEW public.v_deferred_large_files SET (security_invoker = true);
REVOKE ALL ON public.v_deferred_large_files FROM anon;
ALTER VIEW public.v_job_alert_queue_status SET (security_invoker = true);
REVOKE ALL ON public.v_job_alert_queue_status FROM anon;
ALTER VIEW public.v_job_analytics_detailed SET (security_invoker = true);
REVOKE ALL ON public.v_job_analytics_detailed FROM anon;
ALTER VIEW public.v_job_analytics_devices SET (security_invoker = true);
REVOKE ALL ON public.v_job_analytics_devices FROM anon;
ALTER VIEW public.v_job_analytics_geography SET (security_invoker = true);
REVOKE ALL ON public.v_job_analytics_geography FROM anon;
ALTER VIEW public.v_job_analytics_referrers SET (security_invoker = true);
REVOKE ALL ON public.v_job_analytics_referrers FROM anon;
ALTER VIEW public.v_job_analytics_summary SET (security_invoker = true);
REVOKE ALL ON public.v_job_analytics_summary FROM anon;
ALTER VIEW public.v_large_file_extraction_progress SET (security_invoker = true);
REVOKE ALL ON public.v_large_file_extraction_progress FROM anon;
ALTER VIEW public.v_large_file_extraction_summary SET (security_invoker = true);
REVOKE ALL ON public.v_large_file_extraction_summary FROM anon;
ALTER VIEW public.v_latest_social_stats SET (security_invoker = true);
REVOKE ALL ON public.v_latest_social_stats FROM anon;
ALTER VIEW public.v_nov_nominees_photo SET (security_invoker = true);
REVOKE ALL ON public.v_nov_nominees_photo FROM anon;
ALTER VIEW public.v_text_extraction_status SET (security_invoker = true);
REVOKE ALL ON public.v_text_extraction_status FROM anon;
ALTER VIEW public.v_text_extraction_summary SET (security_invoker = true);
REVOKE ALL ON public.v_text_extraction_summary FROM anon;
ALTER VIEW public.v_unread_notifications_count SET (security_invoker = true);
REVOKE ALL ON public.v_unread_notifications_count FROM anon;
ALTER VIEW public.voting_forms SET (security_invoker = true);
REVOKE ALL ON public.voting_forms FROM anon;

-- ============================================================================
-- 3. Restrict EXECUTE on 105 SECURITY DEFINER functions (keep 7 public/pre-auth RPCs)
-- ============================================================================
-- Kept executable by anon (verified public website & CRM pre-auth callers):
--   clear_form_draft, disclaim_claim_token, get_form_draft, resolve_claim_token,
--   save_form_draft, members_preauth_check, get_user_valid_committees

-- 3a. Trigger functions (45): revoke from PUBLIC, anon, authenticated
REVOKE ALL ON FUNCTION public.auto_create_auth_user_from_member() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.auto_create_member_portal_meeting() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.auto_create_subscriber_from_attendee() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.auto_extract_endorsement_candidate_id() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.auto_fetch_member_profile_pictures() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.auto_generate_membership_card() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.auto_link_and_enrich_subscriber() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.auto_sync_quick_link_to_portal() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.call_populate_subscriber_geography() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_bill_sync_status_on_insert() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_audit_log_trigger() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_endorsement_score_request() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.guard_member_privilege_columns() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.increment_job_view_count() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.member_face_embedding_requires_adult() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.queue_slack_avatar_sync() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.queue_unmatched_avatar_sync() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.remove_from_knowledge_on_delete() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.send_endorsement_thankyou_tg() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_donor_to_subscribers() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_email_log_timestamp() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_event_attendee_to_subscribers() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_member_email_to_auth() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_member_last_sign_in() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_quick_link_updates_to_portal() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_table_to_knowledge() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.tg_candidates_recompute_score() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.tg_csc_rollup_total() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_district_lookup() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_email_application_submitted() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_email_job_approved_subscribers() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_email_job_submitted() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_extract_bill_text_on_insert() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_legislation_statistics_refresh() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_notify_exec_job_submitted() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_populate_donor_geography() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_recalculate_email_stats() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_refresh_dashboard_metrics() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_refresh_legislation_statistics() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trigger_sync_dashboard_metrics() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_event_attendee_count() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_job_member_interaction() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_legislator_sponsorship_counts() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_membership_eligible() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.update_sync_needs_on_bill_change() FROM PUBLIC, anon, authenticated;

-- 3b. Authenticated CRM / RLS helper RPCs (14): revoke PUBLIC/anon, grant authenticated + service_role
REVOKE ALL ON FUNCTION public.apply_approved_profile_change(p_change_id uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_approved_profile_change(p_change_id uuid) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.current_user_alias() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_user_alias() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.current_user_is_superadmin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_user_is_superadmin() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_bipartisan_bill_ids() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_bipartisan_bill_ids() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_committee_member_counts() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_committee_member_counts() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_district_historical_candidates(p_district text, p_office text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_district_historical_candidates(p_district text, p_office text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_historical_candidate_profile_by_id(p_id uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_historical_candidate_profile_by_id(p_id uuid) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_knowledge_stats() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_knowledge_stats() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_legislation_statistics(session_filter text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_legislation_statistics(session_filter text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_mec_contributor_profile(p_last_name text, p_first_name text, p_company text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_mec_contributor_profile(p_last_name text, p_first_name text, p_company text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_money_profile(p_entity_type text, p_entity_key text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_money_profile(p_entity_type text, p_entity_key text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_subscriber_event_counts(p_emails text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_subscriber_event_counts(p_emails text[]) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_subscriber_stats() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_subscriber_stats() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.recompute_candidate_score(p_candidate_id uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.recompute_candidate_score(p_candidate_id uuid) TO authenticated, service_role;

-- 3c. Internal / cron / service_role-only functions (46): revoke PUBLIC/anon/authenticated, grant service_role
REVOKE ALL ON FUNCTION public.add_member_field_to_visibility(p_field_name text, p_display_label text, p_field_category text, p_is_visible boolean, p_is_editable boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.add_member_field_to_visibility(p_field_name text, p_display_label text, p_field_category text, p_is_visible boolean, p_is_editable boolean) TO service_role;
REVOKE ALL ON FUNCTION public.batch_update_node_positions(p_updates jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.batch_update_node_positions(p_updates jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.bulk_sync_donors() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bulk_sync_donors() TO service_role;
REVOKE ALL ON FUNCTION public.bulk_sync_event_attendees() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bulk_sync_event_attendees() TO service_role;
REVOKE ALL ON FUNCTION public.call_job_notification_edge_function(p_trigger_type text, p_job_id uuid, p_application_id uuid, p_old_status text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.call_job_notification_edge_function(p_trigger_type text, p_job_id uuid, p_application_id uuid, p_old_status text) TO service_role;
REVOKE ALL ON FUNCTION public.cleanup_expired_tokens() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cleanup_expired_tokens() TO service_role;
REVOKE ALL ON FUNCTION public.count_donors_missing_county() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.count_donors_missing_county() TO service_role;
REVOKE ALL ON FUNCTION public.count_members_missing_county() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.count_members_missing_county() TO service_role;
REVOKE ALL ON FUNCTION public.count_subscribers_missing_county() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.count_subscribers_missing_county() TO service_role;
REVOKE ALL ON FUNCTION public.delete_node_with_cleanup(p_node_id uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.delete_node_with_cleanup(p_node_id uuid) TO service_role;
REVOKE ALL ON FUNCTION public.discover_new_tables() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.discover_new_tables() TO service_role;
REVOKE ALL ON FUNCTION public.enrich_donors_from_census() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.enrich_donors_from_census() TO service_role;
REVOKE ALL ON FUNCTION public.extract_sponsors_from_cached_data() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.extract_sponsors_from_cached_data() TO service_role;
REVOKE ALL ON FUNCTION public.fn_audit_log_archive_dispatch() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_audit_log_archive_dispatch() TO service_role;
REVOKE ALL ON FUNCTION public.fn_auth_anomaly_monitor() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_auth_anomaly_monitor() TO service_role;
REVOKE ALL ON FUNCTION public.fn_create_audit_log_partition(p_month date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_create_audit_log_partition(p_month date) TO service_role;
REVOKE ALL ON FUNCTION public.fn_prune_audit_log_partitions() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_prune_audit_log_partitions() TO service_role;
REVOKE ALL ON FUNCTION public.format_application_status(p_status text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.format_application_status(p_status text) TO service_role;
REVOKE ALL ON FUNCTION public.format_job_type(p_job_type text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.format_job_type(p_job_type text) TO service_role;
REVOKE ALL ON FUNCTION public.get_bills_for_detail_sync(p_limit integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_bills_for_detail_sync(p_limit integer) TO service_role;
REVOKE ALL ON FUNCTION public.get_bills_for_text_extract(p_limit integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_bills_for_text_extract(p_limit integer) TO service_role;
REVOKE ALL ON FUNCTION public.get_candidate_stats() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_candidate_stats() TO service_role;
REVOKE ALL ON FUNCTION public.get_job_notification_template(p_trigger_type job_notification_trigger, p_recipient_type job_notification_recipient) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_job_notification_template(p_trigger_type job_notification_trigger, p_recipient_type job_notification_recipient) TO service_role;
REVOKE ALL ON FUNCTION public.get_or_create_committee_board(p_committee_id uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_or_create_committee_board(p_committee_id uuid) TO service_role;
REVOKE ALL ON FUNCTION public.get_total_api_calls_remaining() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_total_api_calls_remaining() TO service_role;
REVOKE ALL ON FUNCTION public.increment_job_view_count(job_id uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.increment_job_view_count(job_id uuid) TO service_role;
REVOKE ALL ON FUNCTION public.link_hanaway_campaign_participant(p_email text, p_name text, p_zip_code text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.link_hanaway_campaign_participant(p_email text, p_name text, p_zip_code text) TO service_role;
REVOKE ALL ON FUNCTION public.link_sponsors_to_legislators() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.link_sponsors_to_legislators() TO service_role;
REVOKE ALL ON FUNCTION public.log_api_key_call(p_key_id integer, p_success boolean, p_was_rate_limited boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.log_api_key_call(p_key_id integer, p_success boolean, p_was_rate_limited boolean) TO service_role;
REVOKE ALL ON FUNCTION public.manual_refresh_dashboard_metrics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.manual_refresh_dashboard_metrics() TO service_role;
REVOKE ALL ON FUNCTION public.mark_bill_detail_synced(p_bill_id uuid, p_action_count integer, p_vote_count integer, p_version_count integer, p_api_updated_at timestamp with time zone, p_error text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_bill_detail_synced(p_bill_id uuid, p_action_count integer, p_vote_count integer, p_version_count integer, p_api_updated_at timestamp with time zone, p_error text) TO service_role;
REVOKE ALL ON FUNCTION public.mark_bill_sponsors_linked(p_bill_id uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_bill_sponsors_linked(p_bill_id uuid) TO service_role;
REVOKE ALL ON FUNCTION public.mark_bill_text_extracted(p_bill_id uuid, p_error text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_bill_text_extracted(p_bill_id uuid, p_error text) TO service_role;
REVOKE ALL ON FUNCTION public.queue_job_alerts(p_job_id uuid, p_template_id uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.queue_job_alerts(p_job_id uuid, p_template_id uuid) TO service_role;
REVOKE ALL ON FUNCTION public.recalculate_all_legislator_sponsorship_counts() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.recalculate_all_legislator_sponsorship_counts() TO service_role;
REVOKE ALL ON FUNCTION public.recalculate_email_campaign_statistics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.recalculate_email_campaign_statistics() TO service_role;
REVOKE ALL ON FUNCTION public.refresh_crm_dashboard_metrics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_crm_dashboard_metrics() TO service_role;
REVOKE ALL ON FUNCTION public.refresh_legislation_statistics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_legislation_statistics() TO service_role;
REVOKE ALL ON FUNCTION public.refresh_member_email_history() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_member_email_history() TO service_role;
REVOKE ALL ON FUNCTION public.render_notification_template(p_template text, p_variables jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.render_notification_template(p_template text, p_variables jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.request_bill_text_extraction(p_bill_id uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.request_bill_text_extraction(p_bill_id uuid) TO service_role;
REVOKE ALL ON FUNCTION public.reset_api_key_daily_counts() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reset_api_key_daily_counts() TO service_role;
REVOKE ALL ON FUNCTION public.slack_avatar_needs_sync(p_slack_avatar_url text, p_cached_avatar_path text, p_cached_avatar_source_url text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.slack_avatar_needs_sync(p_slack_avatar_url text, p_cached_avatar_path text, p_cached_avatar_source_url text) TO service_role;
REVOKE ALL ON FUNCTION public.trigger_calendar_sync() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.trigger_calendar_sync() TO service_role;
REVOKE ALL ON FUNCTION public.upsert_gmail_account(p_email text, p_access_token text, p_refresh_token text, p_encryption_key text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.upsert_gmail_account(p_email text, p_access_token text, p_refresh_token text, p_encryption_key text) TO service_role;
REVOKE ALL ON FUNCTION public.user_has_committee_access(user_email text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.user_has_committee_access(user_email text) TO service_role;

-- ============================================================================
-- 4. Drop 3 exact redundant duplicate UNIQUE constraints/indexes
-- ============================================================================
-- email_campaign_links: keep email_campaign_links_unique (campaign_id, url)
ALTER TABLE public.email_campaign_links DROP CONSTRAINT IF EXISTS email_campaign_links_campaign_url_unique;
-- email_campaign_recipients: keep email_campaign_recipients_unique (campaign_id, email)
ALTER TABLE public.email_campaign_recipients DROP CONSTRAINT IF EXISTS email_campaign_recipients_campaign_email_unique;
-- slack_user_mapping: keep slack_user_mapping_slack_user_id_key (referenced by FK slack_channel_membership_log_user_mapping_fkey)
ALTER TABLE public.slack_user_mapping DROP CONSTRAINT IF EXISTS slack_user_mapping_slack_user_id_unique;

COMMIT;
