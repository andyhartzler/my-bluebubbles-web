// supabase/functions/openstates-sync-tracked-bills/index.ts
// SELF-CONTAINED VERSION - Syncs tracked bills from OpenStates v3 API
// Uses 10-key rotation pool (get_available_api_key / log_api_key_call)
// Wave 4 access-audit: user-JWT + is_staff() gate OR x-cron-secret + audit_log.

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { handleCors } from "../_shared/cors.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
const supabaseServiceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const supabase = createClient(supabaseUrl, supabaseServiceRoleKey);

const OPEN_STATES_BASE_URL = "https://v3.openstates.org";
const RATE_LIMIT_DELAY_MS = 1500;
const BATCH_SIZE = 10;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret, sentry-trace, baggage",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

// Wave 4 access-audit: accept either staff user JWT OR x-cron-secret header (for pg_cron invocation).
async function requireAuthorized(req: Request) {
  // Path A: cron shared secret
  const cronSecret = Deno.env.get("CRON_SECRET");
  const presented = req.headers.get("x-cron-secret") ?? "";
  if (cronSecret && presented && presented === cronSecret) {
    return { actorId: null, actorRole: "service_role" };
  }
  // Path B: user JWT + is_staff()
  const authHeader = req.headers.get("Authorization") ?? "";
  const jwt = authHeader.replace(/^Bearer /i, "").trim();
  if (!jwt) {
    return {
      error: new Response(JSON.stringify({ error: "Missing Authorization header or x-cron-secret" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }),
    };
  }
  const userClient = createClient(supabaseUrl, supabaseAnonKey, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
  });
  const { data: userData, error: authErr } = await userClient.auth.getUser(jwt);
  if (authErr || !userData?.user) {
    return {
      error: new Response(JSON.stringify({ error: "Invalid or expired JWT" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }),
    };
  }
  const { data: staffCheck, error: staffErr } = await userClient.rpc("is_staff");
  if (staffErr || staffCheck !== true) {
    return {
      error: new Response(JSON.stringify({ error: "Forbidden — staff access required" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }),
    };
  }
  return { actorId: userData.user.id, actorRole: "authenticated" };
}

// ============================================================
// API KEY ROTATION
// ============================================================

async function getApiKey() {
  const { data, error } = await supabase.rpc("get_available_api_key");
  if (!error && data && data.length > 0) {
    return {
      api_key: data[0].api_key,
      key_id: data[0].key_id,
      key_name: data[0].key_name,
      calls_remaining: data[0].calls_remaining,
    };
  }

  const { data: fallbackKey } = await supabase
    .from("legislation_api_keys")
    .select("api_key, id, name, calls_today, calls_limit")
    .eq("is_active", true)
    .eq("is_rate_limited", false)
    .order("calls_today", { ascending: true })
    .limit(1)
    .maybeSingle();

  if (fallbackKey && fallbackKey.calls_today < fallbackKey.calls_limit) {
    return {
      api_key: fallbackKey.api_key,
      key_id: fallbackKey.id,
      key_name: fallbackKey.name,
      calls_remaining: fallbackKey.calls_limit - fallbackKey.calls_today,
    };
  }

  console.log("No API keys available - all exhausted or rate limited");
  return null;
}

async function logApiCall(keyId: number, success: boolean, wasRateLimited = false) {
  const { error } = await supabase.rpc("log_api_key_call", {
    p_key_id: keyId,
    p_success: success,
    p_was_rate_limited: wasRateLimited,
  });
  if (error) {
    console.warn(`log_api_key_call error for key ${keyId}:`, error.message);
  }
}

async function fetchOpenStates(endpoint: string, params?: URLSearchParams) {
  const maxAttempts = 10;
  const maxTransientAttempts = 3;
  let attempts = 0;
  let transientAttempts = 0;

  while (attempts < maxAttempts) {
    const keyInfo = await getApiKey();
    if (!keyInfo) {
      return {
        success: false,
        error: "All API keys exhausted or rate limited",
        rateLimited: true,
      };
    }

    const queryString = params ? `?${params.toString()}` : "";
    const url = `${OPEN_STATES_BASE_URL}${endpoint}${queryString}`;
    console.log(`[Key ${keyInfo.key_id}/${keyInfo.key_name}] Fetching: ${endpoint} (${keyInfo.calls_remaining} remaining)`);

    try {
      const response = await fetch(url, {
        headers: {
          "X-API-KEY": keyInfo.api_key,
          "Accept": "application/json",
        },
        signal: AbortSignal.timeout(25000),
      });

      if (response.status === 429) {
        console.log(`[Key ${keyInfo.key_id}] Rate limited (429), switching to next key...`);
        await response.text().catch(() => "");
        await logApiCall(keyInfo.key_id, false, true);
        attempts++;
        continue;
      }

      if (response.status >= 500) {
        const errorText = await response.text().catch(() => "Unknown error");
        transientAttempts++;
        if (transientAttempts <= maxTransientAttempts) {
          const delayMs = 1500 * transientAttempts;
          console.warn(
            `[Key ${keyInfo.key_id}] Transient upstream ${response.status} on ${endpoint} (attempt ${transientAttempts}/${maxTransientAttempts}), retrying in ${delayMs}ms...`
          );
          await new Promise((r) => setTimeout(r, delayMs));
          continue;
        }
        await logApiCall(keyInfo.key_id, false);
        return {
          success: false,
          error: `API error ${response.status}: ${errorText.substring(0, 200)}`,
          keyId: keyInfo.key_id,
          transient: true,
        };
      }

      if (!response.ok) {
        const errorText = await response.text().catch(() => "Unknown error");
        await logApiCall(keyInfo.key_id, false);
        return {
          success: false,
          error: `API error ${response.status}: ${errorText.substring(0, 200)}`,
          keyId: keyInfo.key_id,
        };
      }

      await logApiCall(keyInfo.key_id, true);
      const data = await response.json();
      return {
        success: true,
        data,
        keyId: keyInfo.key_id,
      };
    } catch (err: any) {
      console.error(`[Key ${keyInfo.key_id}] Fetch error:`, err.message);
      if (err.message?.includes("429") || err.message?.toLowerCase().includes("rate limit")) {
        await logApiCall(keyInfo.key_id, false, true);
        attempts++;
        continue;
      }
      transientAttempts++;
      if (transientAttempts <= maxTransientAttempts) {
        const delayMs = 1500 * transientAttempts;
        await new Promise((r) => setTimeout(r, delayMs));
        continue;
      }
      await logApiCall(keyInfo.key_id, false);
      return {
        success: false,
        error: err.message,
        keyId: keyInfo.key_id,
        transient: true,
      };
    }
  }

  return {
    success: false,
    error: "Exhausted all API key attempts",
    rateLimited: true,
  };
}

async function fetchBill(openstatesBillId: string) {
  const params = new URLSearchParams();
  params.append("include", "sponsorships");
  params.append("include", "actions");
  params.append("include", "votes");
  params.append("include", "documents");
  params.append("include", "versions");
  params.append("include", "abstracts");
  params.append("include", "sources");
  return fetchOpenStates(`/bills/${openstatesBillId}`, params);
}

// ============================================================
// NORMALIZATION HELPERS
// ============================================================

function toDate(value: unknown): string | null {
  if (value === null || value === undefined) return null;
  const s = String(value).trim();
  if (!s) return null;
  const match = s.match(/^(\d{4}-\d{2}-\d{2})/);
  return match ? match[1] : null;
}

function toTimestamp(value: unknown): string | null {
  if (value === null || value === undefined) return null;
  const s = String(value).trim();
  return s === "" ? null : s;
}

function normalizeDistrict(value: unknown): string | null {
  if (value === null || value === undefined) return null;
  const s = String(value).trim();
  if (!s) return null;
  if (/^\d+$/.test(s)) return String(parseInt(s, 10));
  return s.replace(/^0+(?=\d)/, "");
}

function normalizeParty(value: unknown): string | null {
  if (value === null || value === undefined) return null;
  const s = String(value).trim();
  if (!s) return null;
  if (/democrat/i.test(s)) return "Democratic";
  if (/republican/i.test(s)) return "Republican";
  if (/independent/i.test(s)) return "Independent";
  return s;
}

function dedupeSponsorRecords(records: any[]): any[] {
  const seen = new Set<string>();
  const deduped: any[] = [];
  for (const record of records) {
    if (record.name == null || record.sponsorship_classification == null) {
      deduped.push(record);
      continue;
    }
    const key = JSON.stringify([record.bill_id, record.name, record.sponsorship_classification]);
    if (seen.has(key)) continue;
    seen.add(key);
    deduped.push(record);
  }
  return deduped;
}

function dedupeActionRecords(records: any[]): any[] {
  const seen = new Set<string>();
  const deduped: any[] = [];
  for (const record of records) {
    if (!record.action_date || !record.action_description) continue;
    const key = JSON.stringify([record.bill_id, record.action_date, record.action_description]);
    if (seen.has(key)) continue;
    seen.add(key);
    deduped.push(record);
  }
  return deduped;
}

function isSummaryDocument(doc: { note?: string | null; classification?: string | null; primary_link?: string | null }): boolean {
  const cls = (doc.classification || "").toLowerCase();
  const note = (doc.note || "").toLowerCase();
  const url = (doc.primary_link || "").toLowerCase();
  return cls === "summary" || note.includes("summary") || url.includes("sumpdf");
}

// ============================================================
// MAIN SYNC LOGIC
// ============================================================

async function syncSingleBill(trackedBill: any) {
  const result = await fetchBill(trackedBill.openstates_bill_id);
  if (!result.success) {
    return {
      updated: false,
      newActions: 0,
      newVotes: 0,
      newDocuments: 0,
      error: result.error,
      transient: Boolean(result.transient || result.rateLimited),
    };
  }

  const bill = result.data;
  let newActionsCount = 0;
  let newVotesCount = 0;
  let newDocumentsCount = 0;

  const primarySponsor = bill.sponsorships?.find((s: any) => s.primary) || bill.sponsorships?.[0];
  const passedLower = bill.actions?.some(
    (a: any) => a.classification?.includes("passage") && a.organization?.classification === "lower"
  );
  const passedUpper = bill.actions?.some(
    (a: any) => a.classification?.includes("passage") && a.organization?.classification === "upper"
  );
  const signedByGovernor = bill.actions?.some((a: any) => a.classification?.includes("executive-signature"));
  const vetoed = bill.actions?.some((a: any) => a.classification?.includes("executive-veto"));

  const updateData: Record<string, any> = {
    title: bill.title,
    classification: bill.classification || [],
    subjects: bill.subject || [],
    from_organization_id: bill.from_organization?.id || null,
    from_organization_name: bill.from_organization?.name || null,
    from_organization_classification: bill.from_organization?.classification || null,
    abstracts: bill.abstracts || [],
    primary_abstract: bill.abstracts?.[0]?.abstract || null,
    other_titles: bill.other_titles || [],
    other_identifiers: bill.other_identifiers || [],
    related_bills:
      bill.related_bills?.map((rb: any) => ({
        identifier: rb.identifier,
        legislative_session: rb.legislative_session,
        relation_type: rb.relation_type,
      })) || [],
    first_action_date: toDate(bill.first_action_date),
    latest_action_date: toDate(bill.latest_action_date),
    latest_action_description: bill.latest_action_description,
    latest_passage_date: toDate(bill.latest_passage_date),
    openstates_created_at: toTimestamp(bill.created_at),
    openstates_updated_at: toTimestamp(bill.updated_at),
    openstates_url: bill.openstates_url,
    sources: bill.sources || [],
    extras: bill.extras || {},
    passed_lower: Boolean(passedLower),
    passed_upper: Boolean(passedUpper),
    signed_by_governor: Boolean(signedByGovernor),
    vetoed: Boolean(vetoed),
    sponsor_count: bill.sponsorships?.length || 0,
    action_count: bill.actions?.length || 0,
    vote_count: bill.votes?.length || 0,
    version_count: bill.versions?.length || 0,
    document_count: bill.documents?.length || 0,
    primary_sponsor_name: primarySponsor?.name || null,
    primary_sponsor_party: normalizeParty(primarySponsor?.person?.party),
    primary_sponsor_district: normalizeDistrict(primarySponsor?.person?.current_role?.district),
    openstates_data: bill,
    last_synced_at: new Date().toISOString(),
    sync_error: null,
  };

  if (passedLower) {
    const passageAction = bill.actions?.find(
      (a: any) => a.classification?.includes("passage") && a.organization?.classification === "lower"
    );
    if (passageAction) updateData.passed_lower_date = toDate(passageAction.date);
  }
  if (passedUpper) {
    const passageAction = bill.actions?.find(
      (a: any) => a.classification?.includes("passage") && a.organization?.classification === "upper"
    );
    if (passageAction) updateData.passed_upper_date = toDate(passageAction.date);
  }
  if (signedByGovernor) {
    const signAction = bill.actions?.find((a: any) => a.classification?.includes("executive-signature"));
    if (signAction) updateData.signed_date = toDate(signAction.date);
  }
  if (vetoed) {
    const vetoAction = bill.actions?.find((a: any) => a.classification?.includes("executive-veto"));
    if (vetoAction) updateData.veto_date = toDate(vetoAction.date);
  }
  if (bill.votes?.length > 0) {
    const latestVote = [...bill.votes].sort(
      (a: any, b: any) => new Date(b.start_date).getTime() - new Date(a.start_date).getTime()
    )[0];
    updateData.latest_vote_result = latestVote.result;
    updateData.latest_vote_date = toDate(latestVote.start_date);
  }

  await supabase.from("legislation_tracked_bills").update(updateData).eq("id", trackedBill.id);

  // ========================================
  // SYNC ACTIONS (bulk upsert with ON CONFLICT DO NOTHING)
  // ========================================
  if (bill.actions?.length > 0) {
    const actionRecords = dedupeActionRecords(
      bill.actions
        .map((action: any, idx: number) => ({
          bill_id: trackedBill.id,
          openstates_action_id: action.id || null,
          action_date: toDate(action.date),
          action_description: (action.description || "").trim(),
          action_classification: action.classification || [],
          action_order: typeof action.order === "number" ? action.order : idx + 1,
          organization_id: action.organization?.id || null,
          organization_name: action.organization?.name || null,
          organization_classification: action.organization?.classification || null,
          chamber: action.organization?.classification || null,
          related_entities:
            action.related_entities?.map((re: any) => ({
              name: re.name,
              entity_type: re.entity_type,
              organization: re.organization || null,
              person: re.person || null,
            })) || [],
          is_new: true,
        }))
        .filter((r: any) => r.action_date && r.action_description)
    );

    if (actionRecords.length > 0) {
      const { data: insertedActions, error: actError } = await supabase
        .from("legislation_bill_actions")
        .upsert(actionRecords, {
          onConflict: "bill_id,action_date,action_description",
          ignoreDuplicates: true,
        })
        .select("id");
      if (actError) {
        console.error(`Failed to upsert actions for ${trackedBill.bill_identifier}:`, actError.message);
      } else {
        newActionsCount = insertedActions?.length ?? 0;
      }
    }
  }

  // ========================================
  // SYNC SPONSORS (ON CONFLICT DO NOTHING + normalized districts/parties)
  // ========================================
  if (bill.sponsorships?.length > 0) {
    const sponsorRecords = bill.sponsorships
      .filter((s: any) => s && s.name)
      .map((s: any) => ({
        bill_id: trackedBill.id,
        openstates_sponsorship_id: s.id || null,
        name: String(s.name).trim(),
        entity_type: s.entity_type || "person",
        is_primary: Boolean(s.primary),
        sponsorship_classification: s.classification || (s.primary ? "primary" : "cosponsor"),
        openstates_person_id: s.person?.id || null,
        party: normalizeParty(s.person?.party),
        role_title: s.person?.current_role?.title || null,
        role_org_classification: s.person?.current_role?.org_classification || null,
        district: normalizeDistrict(s.person?.current_role?.district),
        division_id: s.person?.current_role?.division_id || null,
        chamber: s.person?.current_role?.org_classification || null,
        organization_id: s.organization?.id || null,
        organization_name: s.organization?.name || null,
        organization_classification: s.organization?.classification || null,
      }));
    const deduped = dedupeSponsorRecords(sponsorRecords);
    const { data: insertedSponsors, error: insertError } = await supabase
      .from("legislation_bill_sponsors")
      .upsert(deduped, {
        onConflict: "bill_id,name,sponsorship_classification",
        ignoreDuplicates: true,
      })
      .select("id");

    if (insertError) {
      console.error(`Failed to upsert sponsors for ${trackedBill.bill_identifier}:`, insertError.message);
    } else {
      console.log(`Upserted ${insertedSponsors?.length || 0} new sponsors for ${trackedBill.bill_identifier}`);
    }
  }

  // ========================================
  // SYNC VOTES
  // ========================================
  if (bill.votes?.length > 0) {
    for (const vote of bill.votes) {
      const { data: existing } = await supabase
        .from("legislation_bill_votes")
        .select("id")
        .eq("openstates_vote_id", vote.id)
        .maybeSingle();
      if (!existing) {
        const voteCounts =
          vote.counts?.reduce((acc: any, c: any) => {
            acc[c.option.toLowerCase()] = c.value;
            return acc;
          }, {}) || {};
        await supabase.from("legislation_bill_votes").insert({
          bill_id: trackedBill.id,
          openstates_vote_id: vote.id,
          vote_identifier: vote.identifier,
          vote_date: toDate(vote.start_date),
          motion_text: vote.motion_text,
          motion_classification: vote.motion_classification || [],
          result: vote.result,
          organization_id: vote.organization?.id || null,
          organization_name: vote.organization?.name || null,
          organization_classification: vote.organization?.classification || null,
          chamber: vote.organization?.classification || null,
          yes_count: voteCounts.yes || 0,
          no_count: voteCounts.no || 0,
          abstain_count: voteCounts.abstain || 0,
          not_voting_count: voteCounts["not voting"] || voteCounts.not_voting || 0,
          absent_count: voteCounts.absent || 0,
          excused_count: voteCounts.excused || 0,
          other_count: voteCounts.other || 0,
          counts_detail: vote.counts || [],
          votes_detail: vote.votes?.map((pv: any) => ({
            id: pv.id,
            voter_name: pv.voter_name,
            option: pv.option,
            party: normalizeParty(pv.voter?.party),
            voter_id: pv.voter?.id || null,
            voter_name_full: pv.voter?.name || null,
            current_role: pv.voter?.current_role || null,
          })),
          sources: vote.sources || [],
          extras: vote.extras || {},
          is_new: true,
        });
        newVotesCount++;
      }
    }
  }

  // ========================================
  // SYNC DOCUMENTS & VERSIONS (single existing-docs lookup + official summary safeguard)
  // ========================================
  const { data: existingDocs } = await supabase
    .from("legislation_bill_documents")
    .select("document_type, note, classification, primary_link")
    .eq("bill_id", trackedBill.id);

  const existingDocKeys = new Set<string>(
    (existingDocs || []).map((d: any) => `${d.document_type}|${d.note}`)
  );
  let hasSummary = (existingDocs || []).some(isSummaryDocument);
  const docsToInsert: any[] = [];

  for (const version of bill.versions || []) {
    const note = (version.note || "Introduced").trim();
    const key = `version|${note}`;
    if (existingDocKeys.has(key)) continue;
    existingDocKeys.add(key);
    const links = (version.links || []).map((l: any) => ({ url: l.url, media_type: l.media_type || null }));
    docsToInsert.push({
      bill_id: trackedBill.id,
      openstates_document_id: version.id || null,
      document_type: "version",
      note,
      document_date: toDate(version.date),
      classification: version.classification || null,
      links,
      primary_link: links[0]?.url || null,
      primary_media_type: links[0]?.media_type || null,
      is_new: true,
    });
  }

  for (const doc of bill.documents || []) {
    const note = (doc.note || "Document").trim();
    const key = `document|${note}`;
    if (existingDocKeys.has(key)) continue;
    existingDocKeys.add(key);
    const links = (doc.links || []).map((l: any) => ({ url: l.url, media_type: l.media_type || null }));
    const row = {
      bill_id: trackedBill.id,
      openstates_document_id: doc.id || null,
      document_type: "document",
      note,
      document_date: toDate(doc.date),
      classification: doc.classification || null,
      links,
      primary_link: links[0]?.url || null,
      primary_media_type: links[0]?.media_type || null,
      is_new: true,
    };
    if (isSummaryDocument(row)) hasSummary = true;
    docsToInsert.push(row);
  }

  // Official summary link safeguard for Senate bills with abstracts
  const officialSourceUrl =
    bill.sources?.find((s: any) => typeof s.url === "string" && (s.url.includes("senate.mo.gov") || s.url.includes("house.mo.gov")))?.url ||
    bill.sources?.[0]?.url ||
    null;
  if ((bill.abstracts?.length || 0) > 0 && officialSourceUrl && !hasSummary) {
    const key = "document|Bill Summary (Introduced)";
    if (!existingDocKeys.has(key)) {
      docsToInsert.push({
        bill_id: trackedBill.id,
        openstates_document_id: null,
        document_type: "document",
        note: "Bill Summary (Introduced)",
        document_date: toDate(bill.latest_action_date) || toDate(bill.first_action_date),
        classification: "summary",
        links: [{ url: officialSourceUrl, media_type: "text/html" }],
        primary_link: officialSourceUrl,
        primary_media_type: "text/html",
        is_new: true,
      });
    }
  }

  if (docsToInsert.length > 0) {
    const { data: insertedDocs, error: docInsertError } = await supabase
      .from("legislation_bill_documents")
      .insert(docsToInsert)
      .select("id");
    if (docInsertError) {
      console.error(`[openstates] document insert failed for bill ${trackedBill.id}: ${docInsertError.message}`);
    } else {
      newDocumentsCount = insertedDocs?.length ?? 0;
    }
  }

  // ========================================
  // UPDATE SYNC STATUS
  // ========================================
  try {
    await supabase.rpc("mark_bill_detail_synced", {
      p_bill_id: trackedBill.id,
      p_action_count: bill.actions?.length || 0,
      p_vote_count: bill.votes?.length || 0,
      p_version_count: bill.versions?.length || 0,
      p_api_updated_at: toTimestamp(bill.updated_at),
      p_error: null,
    });
  } catch (err) {
    console.log("Note: mark_bill_detail_synced not available", err);
  }

  return {
    updated: true,
    newActions: newActionsCount,
    newVotes: newVotesCount,
    newDocuments: newDocumentsCount,
  };
}

// ============================================================
// MAIN HANDLER
// ============================================================

serve(async (req) => {
  const preflight = handleCors(req);
  if (preflight) return preflight;

  const gate = await requireAuthorized(req);
  if ("error" in gate) return gate.error;
  const { actorId, actorRole } = gate;

  const startTime = Date.now();
  const { data: syncLog } = await supabase
    .from("legislation_sync_log")
    .insert({
      sync_type: "incremental",
      status: "running",
      started_at: new Date().toISOString(),
    })
    .select()
    .single();

  try {
    const {
      bill_id,
      mode = "normal",
      limit = BATCH_SIZE,
      session = "2027",
    } = await req.json().catch(() => ({}));

    const targetSession = String(session || "2027");
    let billsToSync: any[] = [];

    if (bill_id) {
      // Single-bill sync remains session-agnostic so historical 2026 bills can still be refreshed from CRM
      const { data } = await supabase.from("legislation_tracked_bills").select("*").eq("id", bill_id).single();
      if (data) billsToSync = [data];
    } else if (mode === "missing_sponsors") {
      const oneHourAgo = new Date(Date.now() - 60 * 60 * 1000).toISOString();
      const { data: allBills } = await supabase
        .from("legislation_tracked_bills")
        .select("*")
        .eq("session", targetSession)
        .not("is_archived", "is", true)
        .is("sync_error", null)
        .or(`last_synced_at.is.null,last_synced_at.lt.${oneHourAgo}`)
        .order("last_synced_at", { ascending: true, nullsFirst: true })
        .limit(100);

      const billsWithoutSponsors: any[] = [];
      let sponsorProbeFailures = 0;
      let billsProbed = 0;

      for (const bill of allBills || []) {
        if (billsWithoutSponsors.length >= limit) break;
        billsProbed++;
        const { data: probe, error: probeError } = await supabase
          .from("legislation_bill_sponsors")
          .select("bill_id")
          .eq("bill_id", bill.id)
          .limit(1);
        if (probeError) {
          sponsorProbeFailures++;
          console.error(`[missing_sponsors mode] sponsor probe failed for ${bill.bill_identifier}:`, probeError);
          continue;
        }
        if ((probe?.length ?? 0) === 0) billsWithoutSponsors.push(bill);
      }

      billsToSync = billsWithoutSponsors;
      console.log(
        `[missing_sponsors mode session=${targetSession}] Probed ${billsProbed}/${(allBills || []).length}, ${billsToSync.length} missing sponsors, ${sponsorProbeFailures} probe failures`
      );
    } else {
      // Normal mode: session-scoped so cron #45 never wastes daily quota on closed 2026 bills
      const sixHoursAgo = new Date(Date.now() - 6 * 60 * 60 * 1000).toISOString();
      const { data } = await supabase
        .from("legislation_tracked_bills")
        .select("*")
        .eq("session", targetSession)
        .not("is_archived", "is", true)
        .is("sync_error", null)
        .or(`last_synced_at.is.null,last_synced_at.lt.${sixHoursAgo}`)
        .order("last_synced_at", { ascending: true, nullsFirst: true })
        .limit(limit);
      billsToSync = data || [];
      console.log(`[normal mode session=${targetSession}] Found ${billsToSync.length} bills needing sync`);
    }

    let totalUpdated = 0;
    let totalNewActions = 0;
    let totalNewVotes = 0;
    let totalNewDocuments = 0;
    let apiCallsMade = 0;
    const errors: Array<{ bill_id: string; bill_identifier: string; error: string }> = [];

    for (let i = 0; i < billsToSync.length; i++) {
      const bill = billsToSync[i];
      try {
        console.log(`[${i + 1}/${billsToSync.length}] Syncing ${bill.bill_identifier} (${bill.session})...`);
        const result = await syncSingleBill(bill);
        apiCallsMade++;
        if (result.error) {
          const err: any = new Error(result.error);
          err.transient = result.transient;
          throw err;
        }
        if (result.updated) totalUpdated++;
        totalNewActions += result.newActions;
        totalNewVotes += result.newVotes;
        totalNewDocuments += result.newDocuments;
        console.log(`[${i + 1}/${billsToSync.length}] ✓ ${bill.bill_identifier} synced`);
      } catch (err: any) {
        console.error(`[${i + 1}/${billsToSync.length}] ✗ Error syncing ${bill.bill_identifier}:`, err.message);
        errors.push({
          bill_id: bill.id,
          bill_identifier: bill.bill_identifier,
          error: err.message,
        });
        const isTransient =
          Boolean(err.transient) ||
          err.message?.includes("429") ||
          err.message?.toLowerCase().includes("rate limit") ||
          /API error 5\d\d/.test(err.message || "");
        if (!isTransient) {
          await supabase
            .from("legislation_tracked_bills")
            .update({ sync_error: err.message?.substring(0, 500) })
            .eq("id", bill.id);
        }
      }

      if (i < billsToSync.length - 1) {
        await new Promise((resolve) => setTimeout(resolve, RATE_LIMIT_DELAY_MS));
      }
    }

    const duration = Date.now() - startTime;
    await supabase
      .from("legislation_sync_log")
      .update({
        status: errors.length > 0 ? "partial" : "success",
        bills_checked: billsToSync.length,
        bills_updated: totalUpdated,
        new_actions_found: totalNewActions,
        new_votes_found: totalNewVotes,
        error_message: errors.length > 0 ? `${errors.length} bills failed to sync` : null,
        error_details: errors.length > 0 ? errors : null,
        completed_at: new Date().toISOString(),
        duration_ms: duration,
      })
      .eq("id", syncLog.id);

    // Audit log (non-blocking)
    supabase
      .from("audit_log")
      .insert({
        action: "EDGE_FN",
        actor_id: actorId,
        actor_role: actorRole,
        schema_name: "public",
        table_name: "edge_fn:openstates-sync-tracked-bills",
        row_id: null,
        context: {
          event: "openstates-sync-tracked-bills",
          mode,
          session: targetSession,
          bills_checked: billsToSync.length,
          bills_updated: totalUpdated,
          error_count: errors.length,
        },
      })
      .then(() => {})
      .catch((e) => console.error("[openstates-sync-tracked-bills] audit_log insert failed:", e));

    return new Response(
      JSON.stringify({
        success: true,
        mode,
        session: targetSession,
        bills_checked: billsToSync.length,
        bills_updated: totalUpdated,
        new_actions_found: totalNewActions,
        new_votes_found: totalNewVotes,
        new_documents_found: totalNewDocuments,
        api_calls_made: apiCallsMade,
        errors: errors.length > 0 ? errors : undefined,
        duration_ms: duration,
      }),
      {
        headers: {
          ...corsHeaders,
          "Content-Type": "application/json",
        },
      }
    );
  } catch (err: any) {
    const duration = Date.now() - startTime;
    await supabase
      .from("legislation_sync_log")
      .update({
        status: "failed",
        error_message: err.message,
        completed_at: new Date().toISOString(),
        duration_ms: duration,
      })
      .eq("id", syncLog?.id);
    console.error("Sync failed:", err);
    return new Response(
      JSON.stringify({
        success: false,
        error: err.message,
      }),
      {
        status: 500,
        headers: {
          ...corsHeaders,
          "Content-Type": "application/json",
        },
      }
    );
  }
});
