// supabase/functions/openstates-orchestrator/index.ts
// SELF-CONTAINED VERSION - Coordinates all 2027+ legislation sync tasks & 10-key API budget (2,500 calls/day)

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const supabase = createClient(supabaseUrl, supabaseServiceRoleKey);

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

interface TaskResult {
  task: string;
  success: boolean;
  details: any;
  api_calls_used: number;
  duration_ms: number;
}

interface SystemStatus {
  session: string;
  totalBills: number;
  keysAvailable: number;
  callsRemaining: number;
  billsNeedingDetailSync: number;
  billsNeedingTextExtract: number;
  billsMissingSponsors: number;
}

// ============================================================
// HELPER FUNCTIONS
// ============================================================

async function getSystemStatus(session: string): Promise<SystemStatus> {
  // Fast path: use M1's legislation_sync_dashboard view when requested session matches active session
  const { data: dashboard } = await supabase
    .from("legislation_sync_dashboard")
    .select("*")
    .limit(1)
    .maybeSingle();

  if (dashboard && String(dashboard.current_session) === session) {
    const totalBills = Number(dashboard.total_bills_current_session ?? 0);
    const withSponsors = Number(dashboard.bills_with_sponsors ?? 0);
    return {
      session,
      totalBills,
      keysAvailable: Number(dashboard.keys_available ?? 0),
      callsRemaining: Number(dashboard.total_calls_remaining ?? 0),
      billsNeedingDetailSync: Number(dashboard.bills_need_detail_sync ?? 0),
      billsNeedingTextExtract: Number(dashboard.bills_need_text_extract ?? 0),
      billsMissingSponsors: Math.max(0, totalBills - withSponsors),
    };
  }

  // Fallback for explicit historical sessions (exact head:true queries, zero 1,000-row cap)
  const { data: apiKeys } = await supabase
    .from("legislation_api_keys")
    .select("calls_today, calls_limit")
    .eq("is_active", true)
    .eq("is_rate_limited", false);

  const callsRemaining = (apiKeys || []).reduce(
    (sum, key) => sum + Math.max(0, key.calls_limit - key.calls_today),
    0
  );

  const sixHoursAgo = new Date(Date.now() - 6 * 60 * 60 * 1000).toISOString();

  const [
    { count: totalBills },
    { count: needSync },
    { count: needText },
    { count: missingSponsors },
  ] = await Promise.all([
    supabase
      .from("legislation_tracked_bills")
      .select("id", { count: "exact", head: true })
      .eq("session", session),
    supabase
      .from("legislation_tracked_bills")
      .select("id", { count: "exact", head: true })
      .eq("session", session)
      .not("is_archived", "is", true)
      .is("sync_error", null)
      .or(`last_synced_at.is.null,last_synced_at.lt.${sixHoursAgo}`),
    supabase
      .from("legislation_tracked_bills")
      .select("id", { count: "exact", head: true })
      .eq("session", session)
      .not("is_archived", "is", true)
      .is("current_bill_text", null)
      .is("sync_error", null),
    supabase
      .from("legislation_tracked_bills")
      .select("id", { count: "exact", head: true })
      .eq("session", session)
      .or("sponsor_count.is.null,sponsor_count.eq.0"),
  ]);

  return {
    session,
    totalBills: totalBills || 0,
    keysAvailable: (apiKeys || []).length,
    callsRemaining,
    billsNeedingDetailSync: needSync || 0,
    billsNeedingTextExtract: needText || 0,
    billsMissingSponsors: missingSponsors || 0,
  };
}

// Task 1: Import newly filed / recently updated bills
async function runImportTask(session: string, maxPages: number): Promise<TaskResult> {
  const startTime = Date.now();

  try {
    const response = await supabase.functions.invoke("openstates-import-session", {
      body: {
        session,
        mode: "api",
        sort: "updated_desc",
        max_pages: maxPages,
        start_page: 1,
        update_existing: false,
      },
    });

    if (response.error) throw new Error(response.error.message);

    return {
      task: "import_session",
      success: true,
      details: response.data,
      api_calls_used: response.data?.api_calls || maxPages,
      duration_ms: Date.now() - startTime,
    };
  } catch (err: any) {
    return {
      task: "import_session",
      success: false,
      details: { error: err.message },
      api_calls_used: 0,
      duration_ms: Date.now() - startTime,
    };
  }
}

// Task 2: Sync bill details for active session
async function runDetailSyncTask(session: string, limit: number): Promise<TaskResult> {
  const startTime = Date.now();

  try {
    const cronSecret = Deno.env.get("CRON_SECRET") ?? "";
    const response = await supabase.functions.invoke("openstates-sync-tracked-bills", {
      headers: cronSecret ? { "x-cron-secret": cronSecret } : undefined,
      body: { mode: "normal", session, limit },
    });

    if (response.error) throw new Error(response.error.message);

    return {
      task: "detail_sync",
      success: true,
      details: response.data,
      api_calls_used: response.data?.api_calls_made || response.data?.bills_checked || 0,
      duration_ms: Date.now() - startTime,
    };
  } catch (err: any) {
    return {
      task: "detail_sync",
      success: false,
      details: { error: err.message },
      api_calls_used: 0,
      duration_ms: Date.now() - startTime,
    };
  }
}

// Task 3: Extract bill text for active session
async function runTextExtractTask(session: string, limit: number): Promise<TaskResult> {
  const startTime = Date.now();

  try {
    const response = await supabase.functions.invoke("extract-bill-text-openstates", {
      body: { session, limit, skip_large_files: true },
    });

    if (response.error) throw new Error(response.error.message);

    return {
      task: "text_extract",
      success: true,
      details: response.data,
      api_calls_used: response.data?.api_calls || 0,
      duration_ms: Date.now() - startTime,
    };
  } catch (err: any) {
    return {
      task: "text_extract",
      success: false,
      details: { error: err.message },
      api_calls_used: 0,
      duration_ms: Date.now() - startTime,
    };
  }
}

// Task 4: Extract sponsors from cached openstates_data via M1 SQL RPC (NO API calls)
async function runSponsorsFromCacheTask(session: string): Promise<TaskResult> {
  const startTime = Date.now();

  try {
    const { data, error } = await supabase.rpc("extract_sponsors_from_cached_data", {
      p_session: session,
    });

    if (error) throw error;

    const extracted =
      typeof data === "number"
        ? data
        : Array.isArray(data) && data[0]
        ? Number(data[0].sponsors_extracted ?? data[0].extracted ?? 0)
        : Number(data?.sponsors_extracted ?? 0);

    return {
      task: "sponsors_from_cache",
      success: true,
      details: { session, sponsors_extracted: extracted, raw: data },
      api_calls_used: 0,
      duration_ms: Date.now() - startTime,
    };
  } catch (err: any) {
    return {
      task: "sponsors_from_cache",
      success: false,
      details: { error: err.message },
      api_calls_used: 0,
      duration_ms: Date.now() - startTime,
    };
  }
}

// Task 5: Link sponsors to legislators via M1 SQL RPC (NO API calls)
async function runSponsorLinkingTask(): Promise<TaskResult> {
  const startTime = Date.now();

  try {
    const { data, error } = await supabase.rpc("link_sponsors_to_legislators");
    if (error) throw error;

    return {
      task: "sponsor_linking",
      success: true,
      details: { sponsors_linked: data || 0 },
      api_calls_used: 0,
      duration_ms: Date.now() - startTime,
    };
  } catch (err: any) {
    return {
      task: "sponsor_linking",
      success: false,
      details: { error: err.message },
      api_calls_used: 0,
      duration_ms: Date.now() - startTime,
    };
  }
}

// ============================================================
// MAIN HANDLER
// ============================================================

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders });
  }

  const startTime = Date.now();

  // Parse body BEFORE inserting into legislation_sync_log so dry_run never leaves an orphaned 'running' row
  const body = await req.json().catch(() => ({}));
  const mode = String(body.mode || "auto");
  const session = String(body.session || "2027");
  const dryRun = body.dry_run === true;

  let orchLogId: string | null = null;

  try {
    const status = await getSystemStatus(session);
    console.log("System status:", status);

    // Budget allocation (10 active OpenStates API keys = 2,500 calls/day):
    // - 20% for new/updated session bill imports (~500 calls/day)
    // - 60% for bill detail sync (~1,500 calls/day; cron #45 also syncs 10 bills every 15 min)
    // - 20% for text extraction fallback (~500 calls/day; normally 0 API calls via legislation_bill_documents)
    const importBudget = Math.floor(status.callsRemaining * 0.2);
    const detailSyncBudget = Math.floor(status.callsRemaining * 0.6);
    const textExtractBudget = Math.floor(status.callsRemaining * 0.2);

    const plan = {
      session,
      total_calls_available: status.callsRemaining,
      import_pages: Math.min(importBudget, 5),
      detail_sync_bills: Math.min(detailSyncBudget, status.billsNeedingDetailSync, 10),
      text_extract_bills: Math.min(textExtractBudget, status.billsNeedingTextExtract, 15),
    };

    console.log("Execution plan:", plan);

    if (dryRun) {
      return new Response(
        JSON.stringify({ success: true, dry_run: true, mode, session, status, plan }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const { data: orchLog } = await supabase
      .from("legislation_sync_log")
      .insert({
        sync_type: "orchestrator",
        status: "running",
        started_at: new Date().toISOString(),
      })
      .select("id")
      .single();
    orchLogId = orchLog?.id ?? null;

    const results: TaskResult[] = [];
    let totalApiCallsUsed = 0;

    if (plan.import_pages > 0 && (mode === "auto" || mode === "import")) {
      console.log(`Running import task (${plan.import_pages} pages, session=${session})...`);
      const result = await runImportTask(session, plan.import_pages);
      results.push(result);
      totalApiCallsUsed += result.api_calls_used;
    }

    if (plan.detail_sync_bills > 0 && totalApiCallsUsed < status.callsRemaining && (mode === "auto" || mode === "detail_sync")) {
      console.log(`Running detail sync task (${plan.detail_sync_bills} bills, session=${session})...`);
      const result = await runDetailSyncTask(session, plan.detail_sync_bills);
      results.push(result);
      totalApiCallsUsed += result.api_calls_used;
    }

    if (plan.text_extract_bills > 0 && (mode === "auto" || mode === "text_extract")) {
      console.log(`Running text extract task (${plan.text_extract_bills} bills, session=${session})...`);
      const result = await runTextExtractTask(session, plan.text_extract_bills);
      results.push(result);
      totalApiCallsUsed += result.api_calls_used;
    }

    if (mode === "auto" || mode === "sponsors") {
      console.log(`Running sponsors from cache task (session=${session})...`);
      const sponsorCacheResult = await runSponsorsFromCacheTask(session);
      results.push(sponsorCacheResult);

      console.log("Running sponsor linking task...");
      const linkResult = await runSponsorLinkingTask();
      results.push(linkResult);
    }

    const duration = Date.now() - startTime;

    const summary = {
      session,
      tasks_run: results.length,
      tasks_succeeded: results.filter((r) => r.success).length,
      tasks_failed: results.filter((r) => !r.success).length,
      total_api_calls_used: totalApiCallsUsed,
      total_duration_ms: duration,
      bills_imported: results.find((r) => r.task === "import_session")?.details?.total_imported || 0,
      bills_synced: results.find((r) => r.task === "detail_sync")?.details?.bills_updated || 0,
      bills_text_extracted: results.find((r) => r.task === "text_extract")?.details?.extracted || 0,
      sponsors_extracted: results.find((r) => r.task === "sponsors_from_cache")?.details?.sponsors_extracted || 0,
      sponsors_linked: results.find((r) => r.task === "sponsor_linking")?.details?.sponsors_linked || 0,
    };

    if (orchLogId) {
      await supabase
        .from("legislation_sync_log")
        .update({
          status: summary.tasks_failed > 0 ? "partial" : "success",
          bills_checked: summary.bills_imported + summary.bills_synced,
          bills_updated: summary.bills_synced + summary.bills_text_extracted,
          completed_at: new Date().toISOString(),
          duration_ms: duration,
          error_details: { plan, results, summary },
        })
        .eq("id", orchLogId);
    }

    return new Response(
      JSON.stringify({ success: true, mode, session, initial_status: status, plan, results, summary }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (err: any) {
    const duration = Date.now() - startTime;

    if (orchLogId) {
      await supabase
        .from("legislation_sync_log")
        .update({
          status: "failed",
          error_message: err.message,
          completed_at: new Date().toISOString(),
          duration_ms: duration,
        })
        .eq("id", orchLogId);
    }

    console.error("Orchestrator error:", err);
    return new Response(
      JSON.stringify({ success: false, error: err.message }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});
