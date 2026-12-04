-- 2026-12-04: Fix two trigger-induced production errors:
--
-- 1. call_populate_subscriber_geography():
--    Skip pg_net HTTP call when NEW.zip_code is NULL or blank. Previously the
--    AFTER INSERT / AFTER UPDATE triggers invoked populate-subscriber-geography
--    even for zip-less subscribers, causing HTTP 400 responses.
--
-- 2. trigger_legislation_statistics_refresh():
--    Remove the synchronous PERFORM public.refresh_legislation_statistics() call.
--    Inserting N sponsors into legislation_bill_sponsors fired
--    trg_update_legislator_sponsorship_counts FOR EACH ROW -> UPDATE
--    legislation_legislators -> trg_refresh_stats_on_legislators FOR EACH STATEMENT
--    N times, executing ~40 aggregate subqueries and locking the single
--    legislation_statistics row N+1 times inside one INSERT (e.g. 85x for HJR 115
--    -> ~11s > authenticator's 8s statement_timeout -> SQLSTATE 57014 / HTTP 500).
--    Schedule refresh_legislation_statistics() asynchronously via pg_cron every
--    10 minutes (~130ms uncontended).

CREATE OR REPLACE FUNCTION public.call_populate_subscriber_geography()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
  request_id bigint;
  v_key text;
BEGIN
  IF NEW.zip_code IS NULL OR btrim(NEW.zip_code) = '' THEN
    RETURN NEW;
  END IF;

  SELECT decrypted_secret INTO v_key
  FROM vault.decrypted_secrets WHERE name = 'anon_key';
  IF v_key IS NULL OR v_key = '' THEN
    RAISE WARNING 'vault secret anon_key is missing or empty; populate-subscriber-geography will be called unauthenticated';
  END IF;

  SELECT net.http_post(
    url := 'https://faajpcarasilbfndzkmd.supabase.co/functions/v1/populate-subscriber-geography',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || coalesce(v_key, '')
    ),
    body := jsonb_build_object('subscriberId', NEW.id::text)
  ) INTO request_id;

  RETURN NEW;
EXCEPTION
  WHEN OTHERS THEN
    -- Don't fail the insert if the HTTP call fails
    RAISE WARNING 'Failed to call populate-subscriber-geography: %', SQLERRM;
    RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.trigger_legislation_statistics_refresh()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
BEGIN
  -- Signal via pg_notify; actual refresh runs asynchronously via pg_cron
  -- (refresh-legislation-statistics) so bulk sponsor/bill writes never
  -- cascade synchronous aggregate refreshes or hit statement_timeout.
  PERFORM pg_notify('legislation_stats_refresh', 'refresh_needed');
  RETURN NULL;
END;
$function$;

DO $cron$
DECLARE
  v_jobid bigint;
BEGIN
  SELECT jobid INTO v_jobid
  FROM cron.job
  WHERE jobname = 'refresh-legislation-statistics';

  IF v_jobid IS NULL THEN
    PERFORM cron.schedule(
      'refresh-legislation-statistics',
      '*/10 * * * *',
      'SELECT public.refresh_legislation_statistics();'
    );
  ELSE
    PERFORM cron.alter_job(
      v_jobid,
      schedule := '*/10 * * * *',
      command := 'SELECT public.refresh_legislation_statistics();',
      active := true
    );
  END IF;
END
$cron$;
